import Foundation

/// Two languages, picked from the system: Russian, otherwise English.
let isRussian = Locale.preferredLanguages.first?.hasPrefix("ru") ?? false

func L(_ en: String, _ ru: String) -> String { isRussian ? ru : en }

/// «сеть», «сети» or «сетей» after a number.
func ruNetworks(_ n: Int) -> String {
    let tens = n % 100, ones = n % 10
    if (11...14).contains(tens) { return "сетей" }
    switch ones {
    case 1: return "сеть"
    case 2, 3, 4: return "сети"
    default: return "сетей"
    }
}
