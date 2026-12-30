import Foundation
import AppKit
import SwiftUI
import Combine

private final class AddProfileViewModel: ObservableObject {
    @Published var profileName: String = ""
    @Published var accountId: String = ""
    @Published var roleName: String = "ReadOnlyAccess"
    @Published var renewAfterAdding: Bool = true
    @Published var isSubmitting: Bool = false
    @Published var errorMessage: String? = nil

    var trimmedName: String {
        profileName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedAccountId: String {
        accountId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedRole: String {
        roleName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var nameHasWhitespace: Bool {
        trimmedName.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
    }

    var isAccountIdValid: Bool {
        trimmedAccountId.count == 12 && trimmedAccountId.allSatisfy(\.isNumber)
    }
}

private struct AddProfileView: View {
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject var vm: AddProfileViewModel

    let onDismiss: () -> Void

    @FocusState private var focusedField: Field?
    private enum Field { case name, accountId, role }

    init(vm: AddProfileViewModel, onDismiss: @escaping () -> Void) {
        self.vm = vm
        self.onDismiss = onDismiss
    }

    private var isDuplicateName: Bool {
        !vm.trimmedName.isEmpty && backend.currentStatus.profiles.contains {
            $0.name.caseInsensitiveCompare(vm.trimmedName) == .orderedSame
        }
    }

    private var canSubmit: Bool {
        !vm.isSubmitting
            && !backend.isRunningOperation
            && !vm.trimmedName.isEmpty
            && !vm.nameHasWhitespace
            && !isDuplicateName
            && vm.isAccountIdValid
            && !vm.trimmedRole.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add AWS Profile")
                .font(.headline)

            Form {
                VStack(alignment: .leading, spacing: 3) {
                    TextField("Profile Name", text: $vm.profileName, prompt: Text("e.g. dev-admin"))
                        .focused($focusedField, equals: .name)
                        .disabled(vm.isSubmitting)
                    if vm.nameHasWhitespace {
                        validationLabel("Profile name cannot contain spaces.")
                    } else if isDuplicateName {
                        validationLabel("A profile named '\(vm.trimmedName)' already exists.")
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        TextField("Account ID", text: $vm.accountId, prompt: Text("12 digits, e.g. 111111111111"))
                            .focused($focusedField, equals: .accountId)
                            .disabled(vm.isSubmitting)
                        if !vm.trimmedAccountId.isEmpty {
                            Image(systemName: vm.isAccountIdValid ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundColor(vm.isAccountIdValid ? .green : .orange)
                        }
                    }
                    if !vm.trimmedAccountId.isEmpty && !vm.isAccountIdValid {
                        validationLabel("Must be exactly 12 numeric digits (\(vm.trimmedAccountId.count)/12).")
                    }
                }

                TextField("SSO Role Name", text: $vm.roleName, prompt: Text("e.g. PowerUserAccess"))
                    .focused($focusedField, equals: .role)
                    .disabled(vm.isSubmitting)

                Toggle("Renew credentials immediately after adding", isOn: $vm.renewAfterAdding)
                    .disabled(vm.isSubmitting)
            }
            .formStyle(.grouped)

            if let errorMessage = vm.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 4)
            }

            HStack {
                if vm.isSubmitting {
                    ProgressView().controlSize(.small)
                    Text("Saving profile...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Cancel") {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(vm.isSubmitting)

                Button("Add Profile") {
                    submit()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(18)
        .frame(width: 440)
        .onAppear {
            DispatchQueue.main.async {
                focusedField = .name
            }
        }
    }

    private func validationLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(.red)
    }

    private func submit() {
        guard canSubmit else { return }
        vm.errorMessage = nil
        vm.isSubmitting = true

        KeyfobBackend.shared.addNewProfile(
            name: vm.trimmedName,
            accountId: vm.trimmedAccountId,
            roleName: vm.trimmedRole,
            renewAfter: vm.renewAfterAdding
        ) { success, errMsg in
            DispatchQueue.main.async {
                vm.isSubmitting = false
                if success {
                    onDismiss()
                } else {
                    vm.errorMessage = errMsg ?? "Unknown error occurred while adding profile."
                }
            }
        }
    }
}

public class AddProfileWindowController: NSWindowController {
    public static let shared = AddProfileWindowController()
    private var currentViewModel: AddProfileViewModel?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Add AWS Profile"
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func showAddWindow() {
        let vm = AddProfileViewModel()
        currentViewModel = vm
        let hosting = NSHostingController(rootView: AddProfileView(vm: vm, onDismiss: { [weak self] in
            self?.window?.close()
        }))
        hosting.sizingOptions = .preferredContentSize
        window?.contentViewController = hosting
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
