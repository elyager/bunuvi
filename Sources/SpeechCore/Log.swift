import os

// View with:
//   log stream --predicate 'subsystem == "dev.elyager.bunuvi"' --info
package enum Log {
    package static let app = Logger(subsystem: "dev.elyager.bunuvi", category: "app")
    package static let audio = Logger(subsystem: "dev.elyager.bunuvi", category: "audio")
    package static let asr = Logger(subsystem: "dev.elyager.bunuvi", category: "asr")
}
