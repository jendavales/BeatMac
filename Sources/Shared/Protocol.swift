// Shared between the root helper (slapd) and the menu bar app.
//
// The helper sends tiny UDP datagrams to 127.0.0.1:<port>:
//   "hit <peak_g>"                a bump/slap was detected, peak dynamic acceleration in g
//   "turn <degrees> <peak_dps>"   running angle of the current turn, sent every minTurnAngle
//                                 degrees (a new turn starts again from a small angle)
//   "alive <hz> <noise>"          once per second while the sensor streams
// For testing, the app also accepts "sim <g>" and "simturn <degrees> <peak_dps>".

enum SlapProtocol {
    static let port: UInt16 = 47474
    static let helperLabel = "local.slapback.slapd"
    /// Smallest rotation angle the app can be set to react to.
    static let minTurnAngle = 15.0
}
