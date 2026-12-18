import SwiftUI

struct ExerciseView: View {
    let exercise: Exercise
    let selection: String?
    let revealed: Bool
    let select: (String) -> Void
    let reveal: (Bool) -> Void
    let submit: () -> Void
    let advance: () -> Void
    var delay: Duration = .seconds(4)

    var body: some View {
        if exercise.mode == .card && revealed {
            cardBack
            action("下一張", perform: advance)
        } else if exercise.mode != .choice && !revealed {
            Section {
                RecallView(exercise: exercise, delay: delay, reveal: reveal)
                    .id(exercise.entry.id)
                    .id(exercise.direction)
                    .id(exercise.options)
            }
        } else {
            Section(exercise.direction == .englishToChinese ? "選出中文意思" : "選出英文單字") {
                Text(exercise.prompt)
                    .font(.title2.bold())
                    .padding(.vertical, 8)
            }
            Section {
                ForEach(exercise.options) { option in
                    let selected = selection == option.id
                    Button {
                        select(option.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                            Text(exercise.label(for: option))
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            action("提交答案", perform: submit)
                .disabled(selection == nil)
        }
    }

    private var cardBack: some View {
        let entry = exercise.entry
        return Section {
            VStack(alignment: .leading, spacing: 10) {
                Text(entry.word).font(.title.bold())
                if !entry.partOfSpeech.isEmpty {
                    Text(entry.partOfSpeech).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(entry.meaning).font(.title3)
                if !entry.example.isEmpty {
                    Divider()
                    Text(entry.example)
                    if !entry.translation.isEmpty {
                        Text(entry.translation).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 12)
        }
    }

    private func action(_ title: LocalizedStringKey, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }
}

private struct RecallView: View {
    let exercise: Exercise
    let delay: Duration
    let reveal: (Bool) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var elapsed: Duration = .zero
    @State private var didReveal = false

    @ViewBuilder private var prompt: some View {
        Text(exercise.direction == .englishToChinese ? "先回想中文意思" : "先回想英文單字")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        Text(exercise.prompt).font(.title.bold())
    }

    var body: some View {
        if exercise.mode == .card {
            Button {
                show(manually: true)
            } label: {
                VStack(spacing: 20) {
                    prompt
                    Label("點一下翻面", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.tint)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            VStack(spacing: 20) {
                prompt
                Text("稍後會自動顯示選項").foregroundStyle(.secondary)
                Button("立即顯示選項") { show(manually: true) }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .task(id: scenePhase) {
                guard scenePhase == .active, !didReveal else { return }
                let start = ContinuousClock.now
                do {
                    try await Task.sleep(for: delay - elapsed)
                } catch {
                    elapsed += start.duration(to: .now)
                    return
                }
                guard !Task.isCancelled else { return }
                show(manually: false)
            }
        }
    }

    private func show(manually: Bool) {
        guard !didReveal else { return }
        didReveal = true
        reveal(manually)
    }
}
