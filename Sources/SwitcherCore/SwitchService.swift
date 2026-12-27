import Foundation

// The same ordered handoff and bounded restoration run on both platforms.

public protocol DesktopControlling: Sendable {
    func closeDesktop() async throws
    func reopenDesktop() async throws
}

public protocol CodexIdentityReading: Sendable {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity
}

public protocol SwitchServicing: Sendable {
    func switchAccount(to targetID: UUID) async throws
}

public struct SwitchService: SwitchServicing {
    public var afterCodexActivation: (@Sendable () async -> Void)?
    public let desktop: any DesktopControlling
    public let store: any AccountStoring
    public let codex: any CodexIdentityReading

    public init(desktop: any DesktopControlling, store: any AccountStoring, codex: any CodexIdentityReading) {
        self.desktop = desktop; self.store = store; self.codex = codex
    }

    public func switchAccount(to targetID: UUID) async throws {
        let target: AccountProfile
        do {
            target = try await store.profile(id: targetID)
            // Activating it would silently put Codex on a different workspace than the label.
            if target.provider == .codex, await store.profileLoginHasRevertedWorkspace(id: targetID) {
                throw AccountStoreError.workspaceRevertedProfile
            }
        } catch {
            throw OperationError.stage(.activateTargetCredential, error)
        }

        switch target.provider {
        case .codex:
            try await switchCodexAccount(to: target)
        case .antigravity:
            try await switchAntigravityAccount(to: target)
        }
    }

    private func switchCodexAccount(to target: AccountProfile) async throws {
        let targetID = target.id
        let originalActiveID: UUID?
        let originalProfile: AccountProfile?

        do {
            let registry = try await store.loadRegistry()
            originalActiveID = registry.activeAccountID
            if let activeID = registry.activeAccountID {
                guard let profile = registry.accounts.first(where: { $0.id == activeID }) else {
                    throw AccountStoreError.activeProfileMissing
                }
                originalProfile = profile
            } else {
                guard await !store.activeCredentialExists() else {
                    throw await store.activeLoginConflictsWithSavedSignIn()
                        ? AccountStoreError.workspaceSwitchedLogin
                        : AccountStoreError.activeProfileMissing
                }
                originalProfile = nil
            }
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }

        do {
            try await desktop.closeDesktop()
        } catch {
            throw OperationError.stage(.closeDesktop, error)
        }

        do {
            if let originalProfile {
                let identity = try await codex.readIdentity(profileHome: await store.activeCodexHome())
                guard identity.matches(originalProfile) else {
                    throw await store.activeLoginConflictsWithSavedSignIn()
                        ? AccountStoreError.workspaceSwitchedLogin
                        : AccountStoreError.activeCredentialMismatch
                }
                try await store.saveCurrentCredential()
            } else if await store.activeCredentialExists() {
                throw AccountStoreError.activeCredentialMismatch
            }
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }

        do {
            try await store.activateTargetCredential(id: targetID)
        } catch {
            throw OperationError.stage(.activateTargetCredential, error)
        }

        do {
            let identity = try await codex.readIdentity(profileHome: await store.activeCodexHome())
            guard identity.matches(target) else {
                throw CodexClientError.identityUnavailable
            }
        } catch {
            throw await restoringOriginalCredential(
                failedStage: .verifyTargetIdentity,
                originalError: error,
                restore: { try await restoreCodexCredential(originalActiveID: originalActiveID) }
            )
        }

        do {
            try await store.commitActiveAccountID(targetID)
        } catch {
            throw await restoringOriginalCredential(
                failedStage: .commitActiveAccountID,
                originalError: error,
                restore: { try await restoreCodexCredential(originalActiveID: originalActiveID) }
            )
        }

        await afterCodexActivation?()
        do {
            try await desktop.reopenDesktop()
        } catch {
            throw OperationError.stage(.reopenDesktop, error)
        }
    }

    private func switchAntigravityAccount(to target: AccountProfile) async throws {
        guard let agStore = store as? any AntigravityAccountStoring else {
            throw OperationError.stage(.activateTargetCredential, AccountStoreError.profileNotFound)
        }
        let targetID = target.id
        let originalActiveID: UUID?
        let originalProfile: AccountProfile?

        do {
            let registry = try await store.loadRegistry()
            originalActiveID = registry.activeAntigravityAccountID
            if let activeID = registry.activeAntigravityAccountID {
                guard let profile = registry.accounts.first(where: { $0.id == activeID && $0.provider == .antigravity }) else {
                    throw AccountStoreError.activeProfileMissing
                }
                originalProfile = profile
            } else {
                guard await !agStore.activeAntigravityCredentialExists() else {
                    throw AccountStoreError.activeProfileMissing
                }
                originalProfile = nil
            }
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }

        do {
            if let originalProfile {
                let identity = try await agStore.readActiveAntigravityIdentity()
                guard identity.matches(originalProfile) else {
                    throw AccountStoreError.activeCredentialMismatch
                }
                try await agStore.saveCurrentAntigravityCredential()
            } else if await agStore.activeAntigravityCredentialExists() {
                throw AccountStoreError.activeCredentialMismatch
            }
        } catch {
            throw OperationError.stage(.saveCurrentCredential, error)
        }

        do {
            try await agStore.activateTargetAntigravityCredential(id: targetID)
        } catch {
            throw OperationError.stage(.activateTargetCredential, error)
        }

        do {
            let identity = try await agStore.readActiveAntigravityIdentity()
            guard identity.matches(target) else {
                throw AntigravityClientError.invalidCredential
            }
        } catch {
            throw await restoringOriginalCredential(
                failedStage: .verifyTargetIdentity,
                originalError: error,
                restore: { try await restoreAntigravityCredential(store: agStore, originalActiveID: originalActiveID) }
            )
        }

        do {
            try await agStore.commitActiveAccountID(targetID, for: .antigravity)
        } catch {
            throw await restoringOriginalCredential(
                failedStage: .commitActiveAccountID,
                originalError: error,
                restore: { try await restoreAntigravityCredential(store: agStore, originalActiveID: originalActiveID) }
            )
        }
    }

    private func restoreCodexCredential(originalActiveID: UUID?) async throws {
        if let originalActiveID {
            try await store.restoreActiveCredential(id: originalActiveID)
        } else {
            try await store.clearActiveCredential()
        }
    }

    private func restoreAntigravityCredential(
        store agStore: any AntigravityAccountStoring,
        originalActiveID: UUID?
    ) async throws {
        if let originalActiveID {
            try await agStore.restoreActiveAntigravityCredential(id: originalActiveID)
        } else {
            try await agStore.clearActiveAntigravityCredential()
        }
    }

    private func restoringOriginalCredential(
        failedStage: SwitchStage,
        originalError: any Error,
        restore: () async throws -> Void
    ) async -> OperationError {
        do {
            try await restore()
            return OperationError.stage(failedStage, originalError)
        } catch let restorationError {
            return OperationError(
                stage: failedStage,
                titleKey: "switch_failed",
                messageKey: nil,
                message: """
                \(originalError.localizedDescription) Restoring the previous credential also failed: \
                \(restorationError.localizedDescription)
                """,
                underlyingDescription: """
                \(String(describing: originalError)); restoration: \
                \(String(describing: restorationError))
                """
            )
        }
    }
}
