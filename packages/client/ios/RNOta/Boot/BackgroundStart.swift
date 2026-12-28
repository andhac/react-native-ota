import Darwin

/// Whether an iOS start is certainly in the background, where nobody can see it.
///
/// `UIApplication.applicationState` cannot tell on its own: an app with scenes reads `.background`
/// on every normal launch until it becomes active, after React Native has asked for its bundle.
/// The role the system gives the process is set from the start. Apple does not document what a
/// role means, so only the one seen for a background start is taken; anything else is counted.
enum BackgroundStart {
  static func isCertain(stateIsBackground: Bool, role: task_role_t?) -> Bool {
    stateIsBackground && role == TASK_NONUI_APPLICATION
  }

  /// Nil when the system does not say.
  static func processRole() -> task_role_t? {
    var policy = task_category_policy_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<task_category_policy_data_t>.size / MemoryLayout<integer_t>.size
    )
    var isDefault: boolean_t = 0
    let result = withUnsafeMutablePointer(to: &policy) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_policy_get(mach_task_self_, task_policy_flavor_t(TASK_CATEGORY_POLICY), $0, &count, &isDefault)
      }
    }
    // isDefault: the system had no role to give and filled one in.
    return result == KERN_SUCCESS && isDefault == 0 ? policy.role : nil
  }
}
