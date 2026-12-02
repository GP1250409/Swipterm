import SwiftUI

extension View {
    func restartRequiredAlert(isPresented: Binding<Bool>, restart: @escaping () -> Void) -> some View {
        alert("Restart Required", isPresented: isPresented) {
            Button("Restart Now", action: restart)
            Button("Later", role: .cancel) {}
        } message: {
            Text("Restart the container for the changes to take effect.")
        }
    }
}
