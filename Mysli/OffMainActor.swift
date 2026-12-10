@concurrent
func offMainActor<Value: Sendable>(_ work: @Sendable () -> Value) async -> Value {
    work()
}
