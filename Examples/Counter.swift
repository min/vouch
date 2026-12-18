// Top-level Swift spec (tla-ts style)
// Run: swift run verity Examples/Counter.swift

var count = 0

func increment() {
    guard count < 5 else { return }
    count += 1
}

// Invariant: intentionally violated after 3 increments
func small() -> Bool {
    count < 3
}
