import Foundation

private extension Array where Element == Int64 {
    func binarySearch(_ t: Int64) -> (index: Int, exact: Bool) {
        var lo = 0, hi = count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if self[mid] == t { return (mid, true) }
            if self[mid] < t { lo = mid + 1 } else { hi = mid - 1 }
        }
        return (lo, false)
    }
}

public final class Warps {
    public let inWidth, inHeight, outWidth, outHeight: Int
    public let steadied: Bool
    private let ptsUs: [Int64]
    private let matrices: [[Float]]
    private var offset: Int64?

    fileprivate init(_ g: WarpGeometry, _ pts: [Int64], _ matrices: [[Float]], _ steadied: Bool) {
        (inWidth, inHeight, outWidth, outHeight) = (g.w, g.h, g.ow, g.oh)
        self.ptsUs = pts
        self.matrices = matrices
        self.steadied = steadied
    }

    public func at(_ presentationTimeUs: Int64) -> [Float] {
        if matrices.count == 1 { return matrices[0] }
        let base = offset ?? (presentationTimeUs &- ptsUs[0])
        offset = base
        let t = presentationTimeUs &- base
        let (i, exact) = ptsUs.binarySearch(t)
        if exact || i == 0 { return matrices[i] }
        if i == ptsUs.count || t &- ptsUs[i-1] <= ptsUs[i] &- t { return matrices[i-1] }
        return matrices[i]
    }
}

// Quaternion storage is (w,x,y,z); project each result to Float before checking crop coverage.
private typealias Q = SIMD4<Double>
private typealias V = SIMD3<Double>
private func dot(_ a: Q, _ b: Q) -> Double {
    a.x*b.x + a.y*b.y + a.z*b.z + a.w*b.w
}
private func norm(_ q: Q) -> Q { q / sqrt(dot(q,q)) }
private func align(_ a: Q, _ b: Q) -> Q { dot(a,b) < 0 ? -b : b }
private func multiply(_ a: Q, _ b: Q) -> Q {
    let w = a.x*b.x - a.y*b.y - a.z*b.z - a.w*b.w
    let x = a.x*b.y + a.y*b.x + a.z*b.w - a.w*b.z
    let y = a.x*b.z - a.y*b.w + a.z*b.x + a.w*b.y
    let z = a.x*b.w + a.y*b.z - a.z*b.y + a.w*b.x
    return Q(w,x,y,z)
}
private func quaternion(_ r: V) -> Q {
    let a = sqrt(r.x*r.x + r.y*r.y + r.z*r.z)
    if a < 1e-12 { return Q(1,r.x/2,r.y/2,r.z/2) }
    let s = sin(a/2)/a
    return Q(cos(a/2), r.x*s, r.y*s, r.z*s)
}
private func vector(_ q: Q) -> V {
    let p = q.x < 0 ? -q : q
    let r = V(p.y,p.z,p.w)
    let v = sqrt(r.x*r.x + r.y*r.y + r.z*r.z)
    return v < 1e-12 ? r*2 : (r/v)*(2*atan2(v,p.x))
}

private struct WarpGeometry {
    let w, h, ow, oh: Int
    let focal: Double
    func matrix(_ rotation: V) -> [Float] {
        let q = quaternion(rotation)
        let (a,x,y,z) = (q.x,q.y,q.z,q.w)
        let rows = [V(1-2*(y*y+z*z), 2*(x*y-a*z), 2*(x*z+a*y)),
                    V(2*(x*y+a*z), 1-2*(x*x+z*z), 2*(y*z-a*x)),
                    V(2*(x*z-a*y), 2*(y*z+a*x), 1-2*(x*x+y*y))]
        let m = rows.map { r in
            V(r.x/focal, r.y/focal, r.z - r.x*Double(ow)/2/focal - r.y*Double(oh)/2/focal)
        }
        var out = [Float](repeating: 0, count: 9)
        let k = [V(focal,0,Double(w)/2), V(0,focal,Double(h)/2), V(0,0,1)]
        for row in 0..<3 {
            for col in 0..<3 {
                let p = k[row]
                out[col*3+row] = Float(p.x*m[0][col] + p.y*m[1][col] + p.z*m[2][col])
            }
        }
        return out
    }

    func fits(_ r: V) -> Bool {
        let m = matrix(r).map(Double.init)
        for x in [0,Double(ow)/2,Double(ow)] {
            for y in [0,Double(oh)/2,Double(oh)] {
                let z = m[2]*x + m[5]*y + m[8]
                let u = (m[0]*x + m[3]*y + m[6])/z
                let v = (m[1]*x + m[4]*y + m[7])/z
                if z <= 0 || u < 0 || u > Double(w) || v < 0 || v > Double(h) { return false }
            }
        }
        return true
    }

    func fit(_ turn: V) -> Double {
        if fits(turn) { return 1 }
        var low = 0.0, high = 1.0
        for _ in 0..<12 {
            let mid = (low+high)/2
            if fits(turn*mid) { low = mid } else { high = mid }
        }
        return low
    }
}

public enum Steady {
    public static func plan(width: Int, height: Int, ptsUs: [Int64], imu: [ImuSample]?, frames: [FrameRecord]?,
                            steadiness: Int, steady: Bool, landscape: Bool) -> Warps? {
        let canSteady = steady && (imu?.count ?? 0) > 1 && frames?.count == ptsUs.count && ptsUs.count > 2
        guard canSteady || landscape else { return nil }
        let (keep, seconds) = steadiness == 1 ? (0.8, 0.3) : steadiness == 3 ? (0.9, 0.12) : (0.85, 0.2)
        let scale = canSteady ? keep : 1.0
        func even(_ x: Double) -> Int { Int(x)/2*2 }
        let ow = even(Double(width)*scale)
        let oh = landscape ? even(Double(ow)*3/4) : even(Double(height)*scale)
        let g = WarpGeometry(w: width,h: height,ow: ow,oh: oh,focal: 0.78125*Double(width))
        guard canSteady, let imu, let frames else { return Warps(g, ptsUs, [g.matrix(.zero)], false) }
        let poses = rotations(imu,frames)
        let span = max(1,frames.last!.timeNs &- frames[0].timeNs)
        let fps = Double(frames.count-1)/(Double(span)/1e9)
        let sigma = max(1,seconds*fps)
        var path = smooth(poses, sigma)
        func turns() -> [V] {
            zip(poses,path).map { a,b in vector(multiply(Q(a.x,-a.y,-a.z,-a.w), b)) }
        }
        for _ in 0..<8 {
            let turn = turns()
            let fits = turn.map(g.fit)
            if fits.allSatisfy({ $0 >= 1 }) { return Warps(g,ptsUs,turn.map(g.matrix),true) }
            let clamped = poses.indices.map { i in norm(multiply(poses[i], quaternion(turn[i]*fits[i]))) }
            path = smooth(clamped, max(1,sigma/4))
        }
        return Warps(g,ptsUs,turns().map { g.matrix($0*g.fit($0)) },true)
    }

    private static func rotations(_ imu: [ImuSample], _ frames: [FrameRecord]) -> [Q] {
        var samples = [Q(1,0,0,0)]
        for i in 1..<imu.count {
            let a = imu[i-1], b = imu[i]
            let dt = Double(b.timeNs &- a.timeNs)/1e9
            let step = V(Double(a.gx+b.gx),Double(-(a.gy+b.gy)),Double(-(a.gz+b.gz)))/2*dt
            samples.append(norm(multiply(samples[i-1],quaternion(step))))
        }
        let times = imu.map { $0.timeNs }
        return frames.map { frame in
            let t = frame.timeNs &+ (frame.exposureNs/2) &+ 10_000_000
            let i = max(1,min(times.count-1,times.binarySearch(t).index))
            let fraction = Double(t &- times[i-1])/Double(max(1,times[i] &- times[i-1]))
            let s = min(1,max(0,fraction))
            return norm(samples[i-1]*(1-s) + align(samples[i-1],samples[i])*s)
        }
    }

    private static func smooth(_ poses: [Q], _ sigma: Double) -> [Q] {
        let reach = Int(3*sigma)
        let weights = (-reach...reach).map { k in exp(-Double(k*k)/(2*sigma*sigma)) }
        return poses.indices.map { i in
            var sum = Q.zero
            for k in -reach...reach {
                let j = min(poses.count-1,max(0,i+k))
                sum += align(poses[i],poses[j])*weights[k+reach]
            }
            return norm(sum)
        }
    }
}
