import Testing

/// Parent of every suite in this target, run one test at a time.
///
/// `TestStore` switches the whole process onto a serial main-thread executor while it is alive. Run in
/// parallel with it, the tests that use a live `Store` would lose the real concurrency they exist to
/// exercise.
@Suite(.serialized)
enum AdapterTests {}
