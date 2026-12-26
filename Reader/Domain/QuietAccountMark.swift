enum QuietAccountMark: Int, CaseIterable, Sendable {
    case horizon
    case arch
    case waves
    case nestedSquares
    case crescent
    case leaf

    static func deterministic(for seed: String) -> QuietAccountMark {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let index = Int(hash % UInt64(allCases.count))
        return allCases[index]
    }
}
