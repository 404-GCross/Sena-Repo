import 'dart:io';

class TaskProcesses {
  final _children = <Process>{};

  void attach(Process child, {required bool stopped}) {
    _children.add(child);
    // A cancellation can arrive while Process.start is awaiting the OS.
    if (stopped) child.kill();
  }

  void detach(Process child) => _children.remove(child);

  void stop() {
    for (final child in _children) {
      child.kill();
    }
  }
}
