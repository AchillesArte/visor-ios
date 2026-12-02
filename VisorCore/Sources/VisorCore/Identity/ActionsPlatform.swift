import Foundation
#if os(Windows)
import WinSDK
#endif

private let mainQueue = Bloks.Opaque(kind: "Object")
private let backgroundQueue = Bloks.Opaque(kind: "Object")

extension Bloks.Registry {
    mutating func platform() {
        deviceFacts()
        preferences()
        dispatchAndTimers()
        animations()
        feedbackAndLinks()
        loginAndCredentials()
        accountLinkingAndFactors()
        commerceAndMedia()

        for name in LOGGING { on(name) { _ in .null } }
    }

    private mutating func deviceFacts() {
        on("bk.action.caa.login.GetUniqueDeviceId", "bk.fx.action.GetFamilyDeviceId",
           "bk.action.mwa.payments.GetDeviceID") { .string($0.session.deviceId) }
        on("bk.action.caa.FetchMachineID") { .string($0.session.machineId) }
        on("bk.action.device.GetDeviceOSVersion") { .int($0.session.host.apiLevel) }
        on("bk.action.mwa.IsDarkModeEnabled") { .bool($0.session.darkMode) }
        on("bk.action.accessibility.GetFontScale") { .double(Double($0.session.host.fontScale)) }
        on("bk.action.accessibility.GetScreenDensity") { .int($0.session.host.densityDpi) }
        on("bk.action.accessibility.IsScreenReaderEnabled") { .bool($0.session.host.screenReader) }
        on("bk.action.accessibility.IsReduceMotionEnabled") { .bool($0.session.host.reduceMotion) }
        on("bk.action.accessibility.IsHighContrastEnabled", "bk.action.accessibility.IsGreyscaleEnabled") { _ in .bool(false) }
        on("bk.action.caa.GetWaterfallId") { _ in .string("") }
        on("bk.action.caa.reg.GetAgeFromBirthdayTimestamp") {
            .int(try ageInYears(birthdaySeconds: javaD2L($0.num(0)), environment: $0.interpreter.env))
        }
        on("bk.action.age.GetOsAgeRange") { c in
            c.session.post { try c.call(c.at(1), c.screenValue, .string("API_NOT_AVAILABLE")) }
            return .null
        }
        on("bk.action.session_store.Get") { .map($0.session.sessionStore) }
    }

    private mutating func preferences() {
        on("bk.action.frl.SetIDForAYMH") { _ in .null }
        on("bk.action.frl.GetDBLData") { .string($0.session.prefs["dbl_data"]?.string ?? "") }
        on("bk.action.frl.SetDBLData") { c in
            c.session.prefs["dbl_data"] = .string(c.at(0).isNull ? "" : c.text(0))
            return .null
        }
        on("bk.action.frl.GetCategoryCount") { c in
            .int(c.categoryCount(for: "category:\(c.text(0))"))
        }
        on("bk.action.frl.IncreaseCategoryCount") { c in
            let key = "category:\(c.text(0))"
            let count = c.categoryCount(for: key) &+ 1
            let entry = CategoryCount(count: count, expiresAt: javaD2L(c.num(1)))
            c.session.prefs[key] = .opaque(Bloks.Opaque(kind: "Pair", object: entry))
            return .int(count)
        }
    }

    private mutating func dispatchAndTimers() {
        on("bk.action.core.Delay") { c in
            let fn = c.at(1)
            _ = try c.session.scheduler.schedule(afterMillis: max(0, javaD2L(c.num(0)))) {
                c.session.post { try c.call(fn, c.screenValue) }
            }
            return .null
        }
        on("bk.action.dispatch.GetMainQueue") { _ in .opaque(mainQueue) }
        on("bk.action.dispatch.GetLowPriBackgroundQueue") { _ in .opaque(backgroundQueue) }
        on("bk.action.DispatchAsync") { c in
            let fn = c.at(1)
            c.session.post { try c.call(fn) }
            return .null
        }
        on("bk.action.timer.Start") { c in
            let id = c.text(4)
            c.session.timers.removeValue(forKey: id)?.cancel()
            let timer = Bloks.BloksTimer(id: id, interval: max(1, javaD2L(c.num(1))),
                                        repeat: Bloks.Interpreter.truthy(c.at(2)), callback: c.at(3), screen: c.screen)
            c.session.timers[id] = timer
            try c.schedule(timer)
            return .null
        }
        on("bk.action.timer.Stop") { c in
            if let timer = c.session.timers[c.text(0)] {
                timer.stopped = true
                timer.future?.cancel()
            }
            return .null
        }
        on("bk.action.timer.Restart") { c in
            if let timer = c.session.timers[c.text(0)], !timer.cancelled {
                timer.future?.cancel()
                timer.stopped = false
                try c.schedule(timer)
            }
            return .null
        }
        on("bk.action.timer.Cancel") { c in
            let id = c.text(c.at(1).isNull ? 0 : 1)
            c.session.timers.removeValue(forKey: id)?.cancel()
            return .null
        }
    }

    private mutating func animations() {
        on("bk.action.animated.easing.CreateCubicBezier") { _ in .null }
        on("bk.action.animated.Create", "bk.action.animated.CreateDimension", "bk.action.animated.CreateColor") { $0.valueAnimation(linear: false) }
        on("bk.action.animation.linear.CreateAnimation") { $0.valueAnimation(linear: true) }
        on("bk.action.animated.CreateSpring") { c in
            .opaque(Bloks.ValueAnimation(onUpdate: c.at(0), onEnd: .null, from: .int(0),
                                         to: .int(1), seconds: 0, linear: false).opaque)
        }
        on("bk.action.animated.Build") { c in
            guard let animation = c.at(0).platformAnimation else { return .null }
            c.session.animations[c.text(1)] = animation
            return .opaque(animation.opaque)
        }
        on("bk.action.animated.StartToken") { c in
            if let animation = c.session.animations[c.text(0)] as? Bloks.Animation { try c.finish(animation) }
            return .null
        }
        on("bk.action.animated.Start", "bk.action.animation.linear.Start") { c in
            if let animation = c.at(0).platformAnimation { try c.finish(animation) }
            return .null
        }
        on("bk.action.animated.StartWithToken") { c in
            if let animation = c.at(0).platformAnimation {
                c.session.animations[c.text(1)] = animation
                try c.finish(animation)
            }
            return .null
        }
        on("bk.action.animation.linear.SetNewEndValue") { c in
            if let animation = c.at(0).platformAnimation as? Bloks.ValueAnimation {
                animation.to = c.at(1)
                animation.done = false
                try c.finish(animation)
            }
            return .null
        }
        on("bk.action.animated.AddOnCompleteListener") { c in
            guard let animation = c.at(0).platformAnimation else { return .null }
            animation.listeners.append(c.at(1))
            return .opaque(animation.opaque)
        }
        on("bk.action.animated.Parallel") { c in
            let set = c.animationSet(2)
            if !c.at(0).isNull { set.listeners.append(c.at(0)) }
            return .opaque(set.opaque)
        }
        on("bk.action.animated.Sequence") { .opaque($0.animationSet(0).opaque) }
        on("bk.action.animated.Stagger") { .opaque($0.animationSet(1).opaque) }
        on("bk.action.animated.Loop") { $0.at(1).platformAnimation.map { .opaque($0.opaque) } ?? .null }
        on("bk.action.animated.GetCurrentValue", "bk.action.animation.linear.GetCurrentValue") {
            ($0.at(0).platformAnimation as? Bloks.ValueAnimation)?.value ?? .null
        }
        on("bk.action.animated.GetCurrentDimensionValue", "bk.action.animated.GetCurrentColorValue") { c in
            guard let value = (c.at(0).platformAnimation as? Bloks.ValueAnimation)?.value, !value.isNull else { return .null }
            return .string(Bloks.Interpreter.javaToString(value))
        }
        on("bk.action.animated.ToAnimator") { $0.at(0).platformAnimation.map { .opaque($0.opaque) } ?? .null }
        on("bk.action.animated.IsInitialized") { .bool($0.session.animations[$0.text(0)] != nil) }
        on("bk.action.animated.GetTotalDuration") { c in
            (c.session.animations[c.text(0)] as? Bloks.ValueAnimation).map { .double($0.seconds) } ?? .null
        }
        on("bk.action.animated.GetCurrentPlayTime") { c in
            .double((c.session.animations[c.text(0)] as? Bloks.ValueAnimation)?.seconds ?? 0)
        }
        on("bk.action.animated.Destroy") { c in
            c.session.animations.removeValue(forKey: c.text(0))
            return .null
        }
        on("bk.action.animated.Cancel", "bk.action.animated.CancelToken", "bk.action.animated.CancelWithToken",
           "bk.action.animated.SetCurrentPlayTime", "bk.action.animation.linear.Cancel") { _ in .null }
        on("bk.action.animated.Pause", "bk.action.animated.Resume") { _ in .bool(false) }
        on("bk.action.animated.cds.UpdateBottomSheet", "bk.action.animated.CreateSharedElementV3") { _ in
            .opaque(Bloks.AnimationSet(children: []).opaque)
        }
    }

    private mutating func feedbackAndLinks() {
        on("bk.action.io.Toast") { c in c.toast(c.at(0).isNull ? nil : c.text(0), 3500) }
        on("bk.action.slv.FWAToast") { c in
            let node = c.node(0)
            let value = node?.runtimeAttr(45) ?? .null
            let text = value.isNull ? nil : Bloks.Interpreter.javaToString(value)
            return c.toast(text, node?.runtimeAttr(42).longValue ?? 4000)
        }
        on("bk.action.HapticFeedback") { c in
            c.session.host.haptic()
            return .null
        }
        on("bk.action.SetBlockScreenshot") { c in
            c.session.host.secure(Bloks.Interpreter.truthy(c.at(0)))
            return .null
        }
        on("bk.action.SetAppCanSleep") { c in
            c.session.host.keepScreenOn(!Bloks.Interpreter.truthy(c.at(0)))
            return .null
        }
        on("bk.action.io.clipboard.SetString") { c in
            if let text = c.str(0), !text.isEmpty { c.session.host.copy(text) }
            return .null
        }
        on("bk.action.errorreporting.ReportError") { c in
            c.session.log("Meta reported: \(c.text(0))")
            return .null
        }
        on("bk.action.debug.internal.DeviceLogV2") { c in
            let items = c.at(0).list?.items ?? []
            let text = items.map(Bloks.Interpreter.javaToString).joined(separator: ", ")
            c.session.trace("device log: \(text)")
            return .null
        }
        on("bk.action.OpenUniversalLink", "bk.action.acp.OpenUrlExternally", "bk.fx.action.OpenURLInIAB",
           "bk.action.frl.OpenUrlWithAuth") { c in
            if let url = c.str(0) { c.session.host.openUrl(url) }
            return .null
        }
        on("bk.action.DeeplinkToOtherAppOrDirectToAppStore") { c in
            if let url = c.str(1) { c.session.host.openUrl(url) }
            return .null
        }
        on("bk.action.bloks.IsAppInstalled") { _ in .bool(false) }
        on("bk.action.share.Text") { c in
            if let text = c.str(0) { c.session.host.shareText(text) }
            return .null
        }
        on("bk.action.mwa.DialPhoneNumber") { c in
            if let number = c.str(0) { c.session.host.dial(number) }
            return .null
        }
        on("bk.action.native.ShareMedia") { _ in .null }
    }

    private mutating func loginAndCredentials() {
        on("bk.action.mwa.EducationPermissionRequest") { try $0.complete(1) }
        on("bk.action.caa.FetchSMSCode") { c in
            try c.call(c.at(1), .null, .string("error"), c.screenValue)
            return .null
        }
        on("bk.action.caa.StartSMSCodeRetriever", "bk.action.caa.ClearSMSCode") { _ in .null }
        on("bk.action.caa.reg.FetchSMSCodeFromRetriever") { _ in .string("") }
        on("bk.action.caa.AcceptOxygenPreloadTos") { _ in .null }
        on("bk.action.caa.ShouldAcceptOxygenPreloadTos", "bk.action.caa.ShouldShowExplicitOxygenPreloadTos") { _ in .bool(false) }
        on("bk.action.caa.login.RemoveProfile") { c in
            c.session.prefs.removeValue(forKey: "dbl_data")
            try c.call(c.at(3), c.screenValue)
            return .null
        }
        on("bk.action.caa.reg.LogoutCurrentUser") { c in
            c.session.sessionStore.removeAll()
            try c.call(c.at(1), .string("SUCCESS"), .string(""))
            return .null
        }
        on("bk.action.caa.FoaFetchOpenIdTokens") { c in
            try c.call(c.at(0), .map(Bloks.RMap()))
            return .null
        }
        on("bk.fx.action.FetchAllAvailableNativeAuthDataForCaller", "bk.fx.action.FetchAllAvailableNativeAuthData") { c in
            try c.call(c.at(2), .list(Bloks.RList()))
            return .null
        }
        on("bk.fx.action.FetchNativeAuthDataWithFeatureSupport") { c in
            try c.call(c.at(4), .list(Bloks.RList()))
            return .null
        }
        on("bk.action.caa.login.FetchCredentialManager") { c in
            try c.call(c.at(1), .string("no_account_selected"), .string(""), .string(""), .string(""),
                       .string(""), .string(""), .string(""))
            return .null
        }
        on("bk.action.caa.login.SaveCredential") { try $0.complete(4) }
        on("bk.action.frl.FetchAndSaveAccountsCenterCookie") { try $0.complete(1) }
        on("bk.action.frl.checkpoint.ResumeSession") { c in
            c.session.log("Meta says the checkpoint is done")
            return .null
        }
        on("bk.action.mma.StartSSOLogin", "bk.action.mma.StartSSOLoginV2") { c in
            c.session.log("Meta asked for a Workplace single sign-on, which Visor does not do")
            return .null
        }
        on("bk.action.CompleteAllLoginDiagnosis", "bk.action.FRXEndFlowEvent") { _ in .null }
        on("bk.action.mwa.payments.CloseAllScreensAndRelaunch") { $0.cancelLogin() }
        on("bk.action.mwa.quickpromotion.Dismiss", "bk.action.mwa.support.OpenFlyTrap") { _ in .null }

        on("bk.action.fx.passkey.CheckDeviceEligibility") { _ in .string("credential_manager_unavailable") }
        on("bk.action.fx.passkey.CreatePasskey") { c in
            let options = c.node(0)
            let failure = options?.runtimeAttr(42) ?? .null
            if failure.isNull {
                try c.call(options?.runtimeAttr(41) ?? .null)
            } else {
                try c.call(failure, .string("Passkeys are not supported"))
            }
            return .null
        }
        on("bk.action.fx.passkey.UsePasskey") { c in
            guard let options = c.node(0), !options.runtimeAttr(44).isNull else { return .null }
            let failure = options.runtimeAttr(43)
            if failure.isNull {
                try c.call(options.runtimeAttr(41))
            } else {
                try c.call(failure, platformMap([
                    ("error_type", .string("android.credentials.GetCredentialException.TYPE_NO_CREDENTIAL")),
                    ("error_message", .string("No credentials available")),
                    ("exception_class", .string("androidx.credentials.exceptions.NoCredentialException"))
                ]))
                try c.call(options.runtimeAttr(52))
            }
            return .null
        }
        on("bk.action.fx.passkey.SignalAllAcceptedCredentials", "bk.action.fx.passkey.SignalCurrentUserDetails",
           "bk.action.fx.passkey.SignalUnknownCredential") { c in
            try c.call(c.node(0)?.runtimeAttr(38) ?? .null, .int(0), .string("Credential Manager unavailable"))
            return .null
        }
    }

    private mutating func accountLinkingAndFactors() {
        on("bk.fx.action.ExitLinkingFlow", "bk.fx.action.TriggerLinkingFlowCallbackV2") { c in
            c.session.log("Meta ended a linking flow: \(c.text(0))")
            return c.cancelLogin()
        }
        on("bk.fx.action.HideInitialLoadingState") { try $0.complete(0) }
        on("bk.fx.action.LoadingOverlay") { _ in .null }
        on("bk.fx.action.UpdateClientLinkageCache", "bk.fx.action.UpdateClientServiceCache") { try $0.complete(1) }
        on("bk.fx.action.FetchWebAuthData") { c in
            if let url = c.str(0) { c.session.host.openUrl(url) }
            try c.call(c.at(2), .null)
            return .null
        }
        on("bk.fx.action.Launch3POAuth", "bk.fx.action.media.OpenMediaPicker", "bk.action.fx.im.ProfilePictureEditorSave") { _ in .null }
        on("bk.action.fx.UnifiedLauncherCompletionHandler") { c in
            if c.str(0) != "success" { c.session.log("Meta's launcher ended: \(c.text(0))") }
            return .null
        }
        on("bk.action.mft.ModularCreateAuthenticationTicket") { c in
            try c.call(c.at(6), platformMap([("error_message", .string("unsupported")), ("exception", .string("")), ("error_code", .int(0))]))
            return .null
        }
        on("bk.action.mft.ModularGeneratePTT") { c in
            try c.call(c.at(11), platformMap([
                ("exception", .string("")), ("error_code", .int(0)), ("error_message", .string("unsupported")),
                ("remaining_attempts", .null), ("auth_factor_expired", .bool(false))
            ]))
            return .null
        }
        on("bk.action.mft.security.GetDeviceKeys") { _ in .list(Bloks.RList()) }
        on("bk.action.mft.security.mfa.IsFactorAvailable", "bk.action.mft.security.mfa.UseFactor") { c in
            let status: RV = c.name.hasSuffix("IsFactorAvailable") ? .bool(false) : .null
            try c.call(c.node(0)?.runtimeAttr(36) ?? .null, status, .string("Factors not available"))
            return .null
        }
        on("bk.action.waffle.AcceptWaDisclosuresAndGenerateWaAuthProof") { c in
            try c.call(c.at(2), .string("Missing required parameters"))
            return .null
        }
        on("bk.action.waffle.FetchWaDataBundleV2") { c in
            try c.call(c.at(2), .string("Invalid or missing use_case parameter"))
            return .null
        }
        on("bk.action.waffle.HasMinimumWhatsAppVersionForIPCFeature") { _ in .bool(false) }
        on("bk.waffle.action.QueryFoaToWaffleEligibility") { c in
            let cb = c.at(1)
            c.session.post { try c.call(cb, .bool(false)) }
            return .null
        }
    }

    private mutating func commerceAndMedia() {
        on("bk.action.frontier.IsLuhnCompliant") { .bool(isLuhnCompliant($0.str(0) ?? "")) }
        on("bk.action.frontier.CreateUPLSessionId") { c in
            .string("upl_\(c.interpreter.env.nowMillis())_\(c.session.uuid())")
        }
        on("bk.action.frontier.IsGooglePayAvailable") { c in
            try c.call(c.at(3), c.screenValue, .bool(false))
            return .null
        }
        on("bk.action.frontier.LaunchGooglePaySheet") { c in
            try c.call(c.at(5), c.screenValue, .string("NOT_SUPPORTED"), .string("Google Pay cannot be launched."))
            return .null
        }
        on("bk.action.frontier.UpdateGooglePaySheet") { _ in .null }
        on("bk.action.commerce.GetPaymentToken") { try $0.complete(3) }
        on("commerce.action.GetCreditCardMetadata", "bk.action.payments.GetCreditCardMetaData") { _ in
            platformMap([("cardType", .string("UNKNOWN")), ("isValid", .bool(false))])
        }
        on("fbpay.action.DAGeneratePTT") { try $0.complete(9) }
        on("bk.action.inapppurchase.FetchPriceAndBuy", "bk.action.inapppurchase.FetchPriceAndBuyV2") { _ in .null }
        on("bk.action.media.LoadAlbums", "bk.action.media.LoadMediaV3") { _ in .null }
        on("bk.action.media.DownloadMultiple") { c in
            try c.call(c.at(3), .map(Bloks.RMap()))
            return .null
        }
        on("authenticity.action.OpenIdCapture", "authenticity.action.OpenSelfieCapture", "authenticity.action.Upload") { c in
            c.session.log("Meta asked for an identity check with the camera, which Visor cannot do")
            return .null
        }
        on("bk.action.UploadV2") { c in
            try c.call(c.at(4), .string("Upload is not supported"))
            return .null
        }
        on("bk.action.aistudio.ShareGuidedConversationResult") { c in
            try c.call(c.node(1)?.runtimeAttr(41) ?? .null, .bool(false))
            return .null
        }
        on("bk.action.survey.ResolveClientSideContext") { c in
            let cb = c.at(2)
            c.session.post { try c.call(cb, .null) }
            return .null
        }
        on("bk.action.rlcp.mwa.ConsentSync", "bk.action.rlcp.mwa.OpenMediaHumanReviewSetting",
           "bk.action.rlcp.mwa.SetMediaHumanReviewEnabled", "bk.action.rlcp.mwa.CSOnConsentApproved",
           "bk.action.nmegai.UpdateAsteriaStatus", "bk.action.mwa.ScreenshotAndShare",
           "bk.action.mwa.SubmitActivityInsightsFeedback", "bk.action.mwa.SubmitActivityInsightsUpdate",
           "bk.action.internal.EditSandboxHostName", "bk.action.TakeAndSaveScreenshot", "bk.action.RequestPermission",
           "bk.action.internal.EngineDescription", "bk.fx.action.FetchFacebookAccountAuthData", "bk.fx.action.UpdateLinkedFBUser",
           "fx.action.crossposting.SetFeedAutoCrossposting", "fx.action.crossposting.SetStoryAutoCrossposting") { _ in .null }
    }
}

private extension Bloks.ActionCall {
    var screenValue: Bloks.RV { screen.map { .opaque($0.opaque) } ?? .null }

    func text(_ index: Int) -> String { Bloks.Interpreter.javaToString(at(index)) }

    func categoryCount(for key: String) -> Int32 {
        guard case .opaque(let value) = session.prefs[key], let entry = value.object as? CategoryCount,
              entry.expiresAt >= interpreter.env.nowMillis() else { return 0 }
        return entry.count
    }

    func valueAnimation(linear: Bool) -> Bloks.RV {
        .opaque(Bloks.ValueAnimation(onUpdate: at(0), onEnd: at(1), from: at(2),
                                     to: at(3), seconds: num(4), linear: linear).opaque)
    }

    func animationSet(_ index: Int) -> Bloks.AnimationSet {
        Bloks.AnimationSet(children: at(index).list?.items.compactMap(\.platformAnimation) ?? [])
    }

    func complete(_ index: Int) throws -> Bloks.RV {
        try call(at(index))
        return .null
    }

    func cancelLogin() -> Bloks.RV {
        session.screens.removeAll()
        session.finish(.cancelled)
        return .null
    }
}

private extension Bloks.RV {
    var platformAnimation: Bloks.Animation? {
        guard case .opaque(let value) = self else { return nil }
        return value.object as? Bloks.Animation
    }
}

private final class CategoryCount {
    let count: Int32
    let expiresAt: Int64

    init(count: Int32, expiresAt: Int64) {
        self.count = count
        self.expiresAt = expiresAt
    }
}

private func platformMap(_ entries: [(String, Bloks.RV)]) -> Bloks.RV {
    let map = Bloks.RMap()
    for (key, value) in entries { map.set(.string(key), value) }
    return .map(map)
}

private func isLuhnCompliant(_ text: String) -> Bool {
    // Kotlin Char is a UTF-16 code unit. isDigit accepts BMP decimal digits,
    // but the reference still subtracts the ASCII character '0'.
    let digits = text.utf16.filter { Unicode.Scalar($0)?.properties.generalCategory == .decimalNumber }
    guard !digits.isEmpty else { return false }
    var sum: Int32 = 0
    for (index, codeUnit) in digits.reversed().enumerated() {
        let digit = Int32(codeUnit) - 48
        let doubled = 2 * digit
        sum &+= index.isMultiple(of: 2) ? digit : (doubled > 9 ? doubled - 9 : doubled)
    }
    return sum % 10 == 0
}

private func ageInYears(birthdaySeconds: Int64, environment: Bloks.Environment) throws -> Int32 {
    guard (-31_557_014_167_219_200...31_556_889_864_403_199).contains(birthdaySeconds) else {
        throw JvmException(cls: "DateTimeException", message: "Instant exceeds minimum or maximum instant")
    }
    let zone = environment.timeZone
    let birthday = localEpochDay(birthdaySeconds, zone: zone)
    guard (-365_243_219_162...365_241_780_471).contains(birthday) else {
        throw JvmException(cls: "DateTimeException", message: "Invalid value for EpochDay (valid values -365243219162 - 365241780471): \(birthday)")
    }
    let start = civilDate(birthday)
    let now = civilDate(localEpochDay(floorDivide(environment.nowMillis(), by: 1000), zone: zone))
    var months = (now.year - start.year) * 12 + now.month - start.month
    if months > 0 && now.day < start.day { months -= 1 }
    if months < 0 && now.day > start.day { months += 1 }
    return Int32(months / 12)
}

private func localEpochDay(_ seconds: Int64, zone: String) -> Int64 {
    // Foundation loses zone offsets for instants near Java's billion-year limits.
    // Earlier dates use the first wall offset, and future rules repeat every 400 Gregorian years.
    let cycleSeconds: Int64 = 146_097 * 86_400
    let offsetDateSeconds: Int64
    if seconds > 20 * cycleSeconds {
        offsetDateSeconds = seconds - (floorDivide(seconds, by: cycleSeconds) - 2) * cycleSeconds
    } else {
        offsetDateSeconds = max(seconds, -cycleSeconds)
    }
    let offset = timeZoneOffset(zone, at: offsetDateSeconds)
    return floorDivide(seconds + Int64(offset), by: 86_400)
}

private func floorDivide(_ value: Int64, by divisor: Int64) -> Int64 {
    let quotient = value / divisor
    return value % divisor < 0 ? quotient - 1 : quotient
}

private func civilDate(_ epochDay: Int64) -> (year: Int64, month: Int64, day: Int64) {
    // Gregorian dates repeat every 400 years. Start each cycle in March so February's leap day is last.
    let marchDay = epochDay + 719_468
    let cycle = floorDivide(marchDay, by: 146_097)
    let dayOfCycle = marchDay - cycle * 146_097
    let yearOfCycle = (dayOfCycle - dayOfCycle / 1460 + dayOfCycle / 36_524 - dayOfCycle / 146_096) / 365
    let dayOfYear = dayOfCycle - (365 * yearOfCycle + yearOfCycle / 4 - yearOfCycle / 100)
    let marchMonth = (5 * dayOfYear + 2) / 153
    let day = dayOfYear - (153 * marchMonth + 2) / 5 + 1
    let month = marchMonth < 10 ? marchMonth + 3 : marchMonth - 9
    let year = cycle * 400 + yearOfCycle + (month <= 2 ? 1 : 0)
    return (year, month, day)
}

private func timeZoneOffset(_ identifier: String, at seconds: Int64) -> Int {
    if let zone = TimeZone(identifier: identifier) {
        return zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(seconds)))
    }
    #if os(Windows)
    // Swift Foundation on Windows can lack named zones. Windows ICU supplies the IANA rules.
    return PlatformICU.shared?.offset(identifier, at: seconds) ?? 0
    #else
    return 0
    #endif
}

#if os(Windows)
private struct PlatformICU {
    typealias Open = @convention(c) (UnsafePointer<UInt16>?, Int32, UnsafePointer<CChar>?, Int32,
                                      UnsafeMutablePointer<Int32>) -> OpaquePointer?
    typealias SetMillis = @convention(c) (OpaquePointer, Double, UnsafeMutablePointer<Int32>) -> Void
    typealias Get = @convention(c) (OpaquePointer, Int32, UnsafeMutablePointer<Int32>) -> Int32
    typealias Close = @convention(c) (OpaquePointer) -> Void

    let open: Open
    let setMillis: SetMillis
    let get: Get
    let close: Close

    static let shared: Self? = {
        let name = Array("icu.dll".utf16) + [0]
        guard let library = name.withUnsafeBufferPointer({
            LoadLibraryExW($0.baseAddress, nil, DWORD(LOAD_LIBRARY_SEARCH_SYSTEM32))
        }) else { return nil }

        guard let open = GetProcAddress(library, "ucal_open"),
              let setMillis = GetProcAddress(library, "ucal_setMillis"),
              let get = GetProcAddress(library, "ucal_get"),
              let close = GetProcAddress(library, "ucal_close") else {
            FreeLibrary(library)
            return nil
        }
        // Keep the DLL loaded for as long as its process-wide function pointers can be called.
        return Self(open: unsafeBitCast(open, to: Open.self), setMillis: unsafeBitCast(setMillis, to: SetMillis.self),
                    get: unsafeBitCast(get, to: Get.self), close: unsafeBitCast(close, to: Close.self))
    }()

    func offset(_ identifier: String, at seconds: Int64) -> Int? {
        var status: Int32 = 0
        let name = Array(identifier.utf16)
        // UCAL_GREGORIAN = 1. ICU status codes <= 0 are success or informational warnings.
        guard let calendar = name.withUnsafeBufferPointer({
            open($0.baseAddress, Int32(clamping: $0.count), nil, 1, &status)
        }) else { return nil }
        defer { close(calendar) }
        guard status <= 0 else { return nil }
        setMillis(calendar, Double(seconds) * 1000, &status)
        let standardOffset = get(calendar, 15, &status) // UCAL_ZONE_OFFSET
        let daylightOffset = get(calendar, 16, &status) // UCAL_DST_OFFSET
        guard status <= 0 else { return nil }
        return (Int(standardOffset) + Int(daylightOffset)) / 1000
    }
}
#endif
