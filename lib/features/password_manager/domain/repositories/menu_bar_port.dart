/// macOS menu bar (status item) -> app.
abstract interface class MenuBarPort {
  /// Starts listening to the menu; call once at startup.
  void initialize();

  /// The user picked "Lock vault". Dropped when nothing is listening.
  Stream<void> get lockRequests;
}
