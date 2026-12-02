import ComposableArchitecture
import SocialKernel

/// `Scope` names both `SocialKernel.Scope` (a record's audience) and TCA's `Scope` reducer. In this
/// module it means the audience; write `ComposableArchitecture.Scope` for the reducer.
typealias Scope = SocialKernel.Scope
