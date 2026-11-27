import Foundation

/// Picks the greeting key from the device's local time. Kept pure and outside
/// the view so it can be tested at fixed hours without changing the simulator.
enum Greeting {
    static func key(for date: Date, calendar: Calendar = .current) -> String {
        switch calendar.component(.hour, from: date) {
        case 5..<12:
            return "Good morning"
        case 12..<17:
            return "Good afternoon"
        default:
            return "Good evening"
        }
    }
}
