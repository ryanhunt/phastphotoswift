import Foundation

/// How long a test waits for something the simulator or a loopback server will do: a command it is about to see, an
/// event, a datagram. Generous, because only a wait that runs out costs its whole length; on CI's loaded runners a
/// simulated round trip has taken hundreds of milliseconds.
let patience: Duration = .seconds(10)

/// Polls `condition` until it holds (true) or `limit` passes (false). Waits for an event, not for a fixed time:
/// use it in place of a sleep that hopes the other task has got far enough.
///
/// A process whose threads are all busy can sleep through the whole limit, and then what it waits for had no turn
/// either. So it also takes a number of looks to give up.
func eventually(within limit: Duration = patience, _ condition: () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + limit
    var looks = 0
    while true {
        if await condition() { return true }
        looks += 1
        if looks >= 500, ContinuousClock.now >= deadline { return false }
        try await Task.sleep(for: .milliseconds(2))
    }
}
