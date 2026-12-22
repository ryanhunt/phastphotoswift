import Testing

@Suite struct WaitingTests {
    /// CI's image tests can hold every thread for longer than the limit. What is awaited had no turn either, so one look
    /// after the deadline says nothing.
    @Test func aWaitThatOversleptLooksAgain() async throws {
        var looks = 0
        #expect(try await eventually(within: .zero) { looks += 1; return looks == 5 })
    }

    @Test func aWaitForNothingEnds() async throws {
        #expect(try await !eventually(within: .zero) { false })
    }
}
