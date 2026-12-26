import Accelerate

/// Stateless utility for computing RMS audio levels.
struct RMSCalculator {
    private init() {}

    /// Compute the root-mean-square level of audio samples using vDSP.
    static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return vDSP.rootMeanSquare(samples)
    }
}
