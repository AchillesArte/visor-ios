import VisorCore

/// Configure the core session's single reconnect loop for the phone.
func companionHostFactory(transports: @escaping (GlassesLink) -> Transport,
                          responders: [Int: Responder],
                          trust: @escaping (IdentityBundle) -> TrustExchange?) -> SessionHostFactoryFn {
    SessionHostFactoryFn { target, bundle in
        var timing = GlassesSession.Timing()
        timing.backoffMillis = [1000, 2000, 4000, 8000, 16000, 30000]
        let session = GlassesSession(transport: transports(target.link), trust: bundle.flatMap(trust), timing: timing)
        for (service, responder) in responders.sorted(by: { $0.key < $1.key }) {
            session.addResponder(service, responder)
        }
        return GlassesSessionHost(session, transports: transports) { bundle.flatMap(trust) }
    }
}
