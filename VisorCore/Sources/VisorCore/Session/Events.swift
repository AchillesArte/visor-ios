import Foundation

/// What the session tells the rest of the app. Ported from core/session/Events.kt.

/// Where the link is.
public enum LinkState: String, Equatable {
    case disconnected = "DISCONNECTED"
    case connecting = "CONNECTING"
    case linkSetup = "LINK_SETUP"
    case trust = "TRUST"
    case ready = "READY"
    case lost = "LOST"
}

public enum SessionEvent: Equatable {
    /// The link moved. [reason] is filled in on `.lost` and empty otherwise.
    case linkStateChanged(LinkState, reason: String = "")
    /// One message from a service, undecoded.
    case serviceData(serviceId: Int, messageType: Int, payload: [UInt8])
    /// Something went wrong and the link did not necessarily end.
    case protocolError(String)
    /// A DataX status frame other than svc36's 0x1000.
    case dataXError(serviceId: Int, channelId: Int, errorId: Int)
    /// A connect attempt failed, and [failure] says what a person could do about it.
    case connectFailed(ConnectFailure)
}

/// Errors core/session raises itself.
public enum SessionError: Error, Equatable {
    /// The handshake did not complete (Kotlin HandshakeException).
    case handshake(String)
    /// A send on a channel this connection has not opened, or under another service's tag (Kotlin ChannelRefused).
    case channelRefused(String)
    /// Kotlin `check(...)` failures: IllegalStateException.
    case illegalState(String)
    /// A bounded wait on the link ran out (Kotlin LinkTimeoutException).
    case linkTimeout(String)
}
