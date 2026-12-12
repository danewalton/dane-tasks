import DaneTasksKit
import SwiftUI

struct RecurrencePicker: View {
    @Binding var selection: TaskRecurrence?

    var body: some View {
        Picker(selection: $selection) {
            Text("Never").tag(TaskRecurrence?.none)
            ForEach(TaskRecurrence.allCases, id: \.self) { rule in
                Text(rule.label).tag(Optional(rule))
            }
        } label: {
            Label("Repeat", systemImage: "repeat")
        }
    }
}
