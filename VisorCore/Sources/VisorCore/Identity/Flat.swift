import Foundation

// Port of Flat.kt: a Meta screen reduced to what it asks of the user, in reading order, to draw in Visor's own look.

/// Kotlin `trimEnd { predicate }` over UTF-16 units.
func kotlinTrimEnd(_ s: String, _ drop: (UInt16) -> Bool) -> String {
    let u = Array(s.utf16)
    var b = u.count
    while b > 0, drop(u[b - 1]) { b -= 1 }
    return String(decoding: u[0..<b], as: UTF16.self)
}

extension Bloks {
    public enum Item {
        case heading(String)
        case paragraph(spans: [Span], error: Bool)
        case field(input: Input, label: String)
        case button(label: String, event: Event, primary: Bool, enabled: Bool)

        /// Paragraph.text: its spans joined.
        public var paragraphText: String? {
            if case .paragraph(let spans, _) = self { return spans.map(\.text).joined() }
            return nil
        }
    }

    public struct Page {
        public let back: Event?
        public let items: [Item]
    }

    public enum Flat {
        /// `title` is a bottom sheet's header, which sits outside its tree.
        public static func of(_ ui: Ui?, title: String? = nil) -> Page {
            var primaryTaken = false
            var out: [Item] = []
            var back: Event?
            if ui != nil, let t = title.map(kotlinTrim), !t.isEmpty { out.append(.heading(t)) }

            func visible(_ u: Ui) -> Bool { !u.style.invisible && u.style.alpha > 0.05 }

            // A button's label may sit in a box faded out for a spinner: read it whatever its alpha.
            func texts(_ u: Ui, _ into: inout [String]) {
                if u.style.invisible { return }
                if let t = u as? Text {
                    let s = kotlinTrim(t.text)
                    if !s.isEmpty { into.append(s) }
                } else if let b = u as? Box {
                    for c in b.children { texts(c, &into) }
                }
            }

            func inputs(_ u: Ui) -> [Input] {
                if let i = u as? Input { return [i] }
                if let b = u as? Box { return b.children.flatMap(inputs) }
                return []
            }

            func filled(_ u: Ui) -> Bool {
                u.style.background != nil || ((u as? Box)?.children.contains(where: filled) ?? false)
            }

            func walk(_ u: Ui) {
                let fields = inputs(u)
                // Code fields are a transparent input over drawn boxes: an input counts even when it is not seen.
                if !visible(u) && fields.isEmpty { return }
                if let b = u as? Box {
                    if let click = b.onClick {
                        var words: [String] = []
                        texts(b, &words)
                        if !fields.isEmpty {
                            for f in fields { out.append(.field(input: f, label: f.label.isEmpty ? (words.first ?? "") : f.label)) }
                            return
                        }
                        var seen = Set<String>()
                        let label = words.filter { seen.insert($0).inserted }.joined(separator: " ")
                        // A code field's drawn boxes, one character each, only focus the field.
                        if !words.isEmpty && words.allSatisfy({ $0.utf16.count <= 1 }) { return }
                        if label.isEmpty {
                            let hasControl = out.contains { if case .field = $0 { return true }; if case .button = $0 { return true }; return false }
                            if back == nil && !hasControl { back = click }
                        } else {
                            // The first filled button is the screen's main one; later filled ones are secondary.
                            let primary = filled(b) && !primaryTaken
                            if primary { primaryTaken = true }
                            out.append(.button(label: label, event: click, primary: primary, enabled: b.enabled))
                        }
                        return
                    }
                    for c in b.children { walk(c) }
                } else if let t = u as? Text {
                    let spans = t.spans
                    if spans.allSatisfy({ kotlinTrim($0.text).isEmpty }) { return }  // isBlank
                    let single: Event? = spans.count == 1 ? spans[0].onClick : nil
                    if let whole = t.onClick ?? single {
                        out.append(.button(label: kotlinTrim(t.text), event: whole, primary: false, enabled: true))
                        return
                    }
                    // Kotlin maxOrNull folds with Math.max: a NaN size makes the maximum NaN.
                    let sizes = spans.compactMap(\.sizeSp)
                    let size: Float = sizes.contains { $0.isNaN } ? .nan : sizes.max() ?? 0
                    let error = spans.contains { $0.color.map(reddish) == true }
                    if size >= 20 && !error { out.append(.heading(kotlinTrim(t.text))) } else { out.append(.paragraph(spans: spans, error: error)) }
                } else if let i = u as? Input {
                    if !i.style.invisible { out.append(.field(input: i, label: i.label)) }
                }
            }

            if let ui { walk(ui) }
            // Labels the screen repeats around a field (a floating label and its copy) are the field's, not paragraphs.
            func clean(_ s: String) -> String { kotlinTrimEnd(kotlinTrim(s)) { $0 == 0x2C } }
            let labels = Set(out.compactMap { if case .field(_, let l) = $0 { return clean(l) }; return nil })
            var seenKeys = Set<String>()
            var kept: [Item] = []
            for item in out {
                if let p = item.paragraphText, labels.contains(clean(p)) { continue }
                // distinctBy: paragraphs and headings by text; fields and buttons by identity (never equal).
                switch item {
                case .paragraph: if !seenKeys.insert("p:" + item.paragraphText!).inserted { continue }
                case .heading(let h): if !seenKeys.insert("h:" + h).inserted { continue }
                default: break
                }
                kept.append(item)
            }
            // Without a large text, the first line before the first field is the screen's title.
            let hasHeading = kept.contains { if case .heading = $0 { return true }; return false }
            if hasHeading { return Page(back: back, items: kept) }
            let first = kept.firstIndex { if case .paragraph(_, let e) = $0 { return !e }; return false }
            let field = kept.firstIndex { if case .field = $0 { return true }; return false }
            if let first, field == nil || first < field! {
                kept[first] = .heading(kept[first].paragraphText!)
            }
            return Page(back: back, items: kept)
        }

        private static func reddish(_ argb: Int64) -> Bool {
            let r = (argb >> 16) & 0xFF, g = (argb >> 8) & 0xFF, b = argb & 0xFF
            return r > 180 && g < 110 && b < 110
        }
    }
}
