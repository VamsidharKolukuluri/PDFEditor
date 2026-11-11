import SwiftUI

/// Sheet shown when an encrypted PDF needs a password. A wrong attempt shows an
/// inline explanation.
struct PasswordSheet: View {
    let wrongAttempt: Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var password: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("This PDF is password-protected", systemImage: "lock.fill")
                .font(.headline)

            Text("Enter the password to open this document.")
                .foregroundStyle(.secondary)
                .font(.callout)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { submit() }

            if wrongAttempt {
                Text("That password didn’t work. Try again.")
                    .foregroundStyle(.red)
                    .font(.callout)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Open") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear { focused = true }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        onSubmit(password)
    }
}
