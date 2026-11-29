import Testing

extension Trait where Self == ConditionTrait {
    /// For tests that talk to a loopback server (`ISTestServer`, `UDPAgent`). On GitHub's iOS simulators loopback
    /// sockets are unreliable: on 28-29 Nov 2026 the UDP agent heard nothing, and TCP sessions and probes timed out,
    /// in different tests each run, whatever the timeouts. The macOS job runs these tests; the simulator job runs the
    /// rest.
    static var loopbackSockets: Self {
        .disabled(if: runningOnSimulator, "loopback sockets are unreliable on CI simulators; the macOS job runs this")
    }
}

#if targetEnvironment(simulator)
let runningOnSimulator = true
#else
let runningOnSimulator = false
#endif
