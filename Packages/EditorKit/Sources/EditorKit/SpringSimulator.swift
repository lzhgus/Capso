import Foundation

/// An analytical closed-form damped harmonic oscillator for smooth animations.
///
/// The spring is characterised by three physical constants:
/// - **stiffness** (`k`) — restoring force per unit displacement
/// - **damping** (`c`) — resistive force proportional to velocity
/// - **mass** (`m`) — inertia of the simulated object
///
/// Given those constants the simulator derives:
/// - Natural frequency: `ω₀ = sqrt(k / m)`
/// - Damping ratio:     `ζ  = c / (2 * sqrt(k * m))`
///
/// And uses the appropriate analytical solution for each regime:
/// - `ζ < 1` → underdamped (oscillatory)
/// - `ζ ≈ 1` → critically damped (fastest non-oscillatory)
/// - `ζ > 1` → overdamped (slow exponential decay)
public struct SpringSimulator: Sendable {

    // MARK: - Result type

    public struct StepResult: Sendable {
        public var position: Double
        public var velocity: Double
    }

    // MARK: - Public properties

    public let stiffness: Double   // k
    public let damping: Double     // c
    public let mass: Double        // m

    internal enum Regime: Sendable {
        case criticallyDamped(omega0: Double)
        case underdamped(zetaOmega0: Double, omega0Sq: Double, omegaD: Double)
        case overdamped(s1: Double, s2: Double, invS1MinusS2: Double)

        init(stiffness: Double, damping: Double, mass: Double) {
            let omega0 = (stiffness / mass).squareRoot()
            let zeta   = damping / (2.0 * (stiffness * mass).squareRoot())
            if abs(zeta - 1.0) < 1e-6 {
                self = .criticallyDamped(omega0: omega0)
            } else if zeta < 1.0 {
                let omegaD = omega0 * (1.0 - zeta * zeta).squareRoot()
                self = .underdamped(
                    zetaOmega0: zeta * omega0,
                    omega0Sq: omega0 * omega0,
                    omegaD: omegaD
                )
            } else {
                let sqrtTerm = (zeta * zeta - 1.0).squareRoot()
                let s1 = -omega0 * (zeta + sqrtTerm)
                let s2 = -omega0 * (zeta - sqrtTerm)
                self = .overdamped(s1: s1, s2: s2, invS1MinusS2: 1.0 / (s1 - s2))
            }
        }
    }

    /// Precomputed 2×2 analytical state-transition matrix for a fixed time step `dt`.
    /// Eliminates per-step `exp`/`cos`/`sin`/division calls when stepping at constant `dt`.
    internal struct TransitionMatrix: Sendable {
        let c00: Double
        let c01: Double
        let c10: Double
        let c11: Double

        static let identity = TransitionMatrix(c00: 1, c01: 0, c10: 0, c11: 1)

        init(c00: Double, c01: Double, c10: Double, c11: Double) {
            self.c00 = c00
            self.c01 = c01
            self.c10 = c10
            self.c11 = c11
        }

        init(regime: Regime, deltaTime dt: Double) {
            switch regime {
            case .criticallyDamped(let omega0):
                let e = exp(-omega0 * dt)
                let omega0Dt = omega0 * dt
                self.c00 = e * (1.0 + omega0Dt)
                self.c01 = e * dt
                self.c10 = -e * omega0 * omega0Dt
                self.c11 = e * (1.0 - omega0Dt)

            case .underdamped(let zetaOmega0, let omega0Sq, let omegaD):
                let e = exp(-zetaOmega0 * dt)
                let angle = omegaD * dt
                let eCos = e * cos(angle)
                let eSinOverOmegaD = (e * sin(angle)) / omegaD
                let zetaTerm = zetaOmega0 * eSinOverOmegaD
                self.c00 = eCos + zetaTerm
                self.c01 = eSinOverOmegaD
                self.c10 = -omega0Sq * eSinOverOmegaD
                self.c11 = eCos - zetaTerm

            case .overdamped(let s1, let s2, let invS1MinusS2):
                let e1 = exp(s1 * dt)
                let e2 = exp(s2 * dt)
                self.c00 = (s1 * e2 - s2 * e1) * invS1MinusS2
                self.c01 = (e1 - e2) * invS1MinusS2
                self.c10 = (s1 * s2 * (e2 - e1)) * invS1MinusS2
                self.c11 = (s1 * e1 - s2 * e2) * invS1MinusS2
            }
        }

        init(stiffness: Double, damping: Double, mass: Double, deltaTime dt: Double) {
            self.init(regime: Regime(stiffness: stiffness, damping: damping, mass: mass), deltaTime: dt)
        }
    }

    private let regime: Regime
    private var cachedDT: Double
    private var cachedMatrix: TransitionMatrix

    public private(set) var currentPosition: Double
    public private(set) var currentVelocity: Double

    // MARK: - Init

    public init(stiffness: Double, damping: Double, mass: Double) {
        self.stiffness = stiffness
        self.damping   = damping
        self.mass      = mass
        self.regime    = Regime(stiffness: stiffness, damping: damping, mass: mass)
        self.cachedDT  = .nan
        self.cachedMatrix = .identity
        self.currentPosition = 0.0
        self.currentVelocity = 0.0
    }

    // MARK: - Reset

    public mutating func reset(position: Double, velocity: Double = 0) {
        currentPosition = position
        currentVelocity = velocity
    }

    // MARK: - Step

    /// Advance the simulation by `dt` seconds toward `target`.
    ///
    /// Uses the exact analytical solution so large time steps remain stable.
    @discardableResult
    public mutating func step(toward target: Double, deltaTime dt: Double) -> StepResult {
        let position = currentPosition
        let velocity = currentVelocity
        let displacement = position - target

        // Early exit: already settled
        if abs(displacement) < 1e-10 && abs(velocity) < 1e-10 {
            currentPosition = target
            currentVelocity = 0.0
            return StepResult(position: target, velocity: 0.0)
        }

        if dt != cachedDT {
            cachedMatrix = TransitionMatrix(regime: regime, deltaTime: dt)
            cachedDT = dt
        }

        let m = cachedMatrix
        let newPosition = target + m.c00 * displacement + m.c01 * velocity
        let newVelocity = m.c10 * displacement + m.c11 * velocity

        currentPosition = newPosition
        currentVelocity = newVelocity
        return StepResult(position: newPosition, velocity: newVelocity)
    }
}

// MARK: - Spring2D

/// Convenience wrapper applying independent spring simulations along X and Y,
/// accelerated with `SIMD2<Double>` and cached analytical state-transition coefficients.
public struct Spring2D: Sendable {
    private let regime: SpringSimulator.Regime
    private var cachedDT: Double
    private var cachedMatrix: SpringSimulator.TransitionMatrix
    private var position: SIMD2<Double>
    private var velocity: SIMD2<Double>

    public var x: Double { position.x }
    public var y: Double { position.y }

    public init(stiffness: Double, damping: Double, mass: Double) {
        self.regime = SpringSimulator.Regime(stiffness: stiffness, damping: damping, mass: mass)
        self.cachedDT = .nan
        self.cachedMatrix = .identity
        self.position = .zero
        self.velocity = .zero
    }

    public mutating func reset(x: Double, y: Double) {
        position = SIMD2<Double>(x, y)
        velocity = .zero
    }

    @discardableResult
    public mutating func step(
        towardX targetX: Double,
        y targetY: Double,
        deltaTime dt: Double
    ) -> (x: Double, y: Double) {
        let target = SIMD2<Double>(targetX, targetY)
        let displacement = position - target

        if abs(displacement.x) < 1e-10
            && abs(displacement.y) < 1e-10
            && abs(velocity.x) < 1e-10
            && abs(velocity.y) < 1e-10 {
            position = target
            velocity = .zero
            return (targetX, targetY)
        }

        if dt != cachedDT {
            cachedMatrix = SpringSimulator.TransitionMatrix(regime: regime, deltaTime: dt)
            cachedDT = dt
        }

        let m = cachedMatrix
        let newPosition = target + m.c00 * displacement + m.c01 * velocity
        let newVelocity = m.c10 * displacement + m.c11 * velocity
        position = newPosition
        velocity = newVelocity
        return (newPosition.x, newPosition.y)
    }
}
