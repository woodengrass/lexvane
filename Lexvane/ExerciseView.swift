import SwiftUI

struct ExerciseView: View {
    let exercise: Exercise
    let revealed: Bool
    let feedback: PracticeAnswer?
    let cardDetail: CardDetail
    let choiceUnavailable: Bool
    let phase: StudyPhase?
    let studying: Bool
    let select: (String) -> Void
    let reveal: (Bool) -> Void
    let cardPhase: (StudyPhase) -> Void
    let rate: (Bool) -> Void
    let advance: () -> Void
    let delay: Duration

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var feedbackFocused: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var promptSize: CGFloat = 46

    private static let options = Exercise.OptionCache()

    // The planner can choose a quiz even on a step that normally starts as a card.
    static func choiceUnavailable(for exercise: Exercise, in session: StudySession) -> Bool {
        guard exercise.mode == .card else { return false }
        return Exercise.make(entry: exercise.entry, words: session.catalog.words, step: session.step - 1,
                             choiceCount: session.policy.choiceCount, paused: session.paused,
                             mode: .choice, direction: exercise.direction, cache: options).mode == .card
    }

    var body: some View {
        Group {
            if exercise.mode == .card {
                flashcard
            } else {
                choices
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func headline(_ text: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(text)
                .font(.system(size: promptSize, weight: .bold, design: .rounded))
                .fixedSize()
            Text(text)
                .font(.largeTitle.bold())
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
    }

    private var back: Bool { phase == .reading || phase == .example }

    private var flashcard: some View {
        VStack(spacing: 16) {
            TurningCard(angle: back ? 180 : 0) { showingBack in
                GeometryReader { card in
                    ScrollView {
                        if showingBack {
                            cardBack
                                .padding(20)
                                .frame(maxWidth: .infinity, minHeight: card.size.height)
                                .background {
                                    Color.clear
                                        .contentShape(Rectangle())
                                        .onTapGesture(perform: flip)
                                        .accessibilityHidden(true)
                                }
                        } else {
                            Button(action: flip) {
                                VStack(spacing: 16) {
                                    Spacer(minLength: 0)
                                    headline(exercise.prompt)
                                    Spacer(minLength: 0)
                                    Label("點一下翻面", systemImage: "arrow.triangle.2.circlepath")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                                .multilineTextAlignment(.center)
                                .padding(20)
                                .frame(maxWidth: .infinity, minHeight: card.size.height)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(exercise.prompt)
                            .accessibilityHint("翻面看答案")
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(showingBack)
                    .transition(.identity)
                }
                .exerciseSurface()
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.38), value: back)

            if choiceUnavailable {
                Text(exercise.direction == .englishToChinese
                     ? "這張卡不計分，英選中辨認未驗證。"
                     : "這張卡不計分，中選英辨認未驗證。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                rating(false)
                rating(true)
            }
            .disabled(!revealed)
        }
    }

    private func flip() {
        if revealed {
            cardPhase(back ? .recall : .reading)
        } else {
            reveal(true)
        }
    }

    private var cardBack: some View {
        let entry = exercise.entry
        return VStack(spacing: 32) {
            Button(action: flip) {
                VStack(spacing: 10) {
                    headline(exercise.label(for: entry))
                    if cardDetail != .answerOnly, !entry.partOfSpeech.isEmpty {
                        Text(entry.partOfSpeech)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("翻回正面")
            if case let .usage(english, translation) = cardDetail {
                CardUsage(english: english, translation: translation, expanded: phase == .example, cardPhase: cardPhase)
            }
        }
        .multilineTextAlignment(.center)
    }

    private func rating(_ familiar: Bool) -> some View {
        let color: Color = familiar ? .green : .orange
        return Button {
            rate(familiar)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: familiar ? "checkmark.circle.fill" : "arrow.counterclockwise.circle.fill")
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(familiar ? "熟" : "不熟")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.title3.bold())
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(familiar ? "熟" : "不熟")
        .accessibilityHint("記下自評，換下一題")
    }

    private var choices: some View {
        GeometryReader { space in
            let count = CGFloat(exercise.options.count)
            let rowHeight = max(54, (space.size.height * 0.54 - 10 * (count - 1)) / count)
            let rowsHeight = (rowHeight + 10) * count - 10
            ScrollView {
                VStack(spacing: 16) {
                    question(height: max(120, space.size.height - rowsHeight - 16))
                    if exercise.mode == .delayed && !revealed && feedback == nil {
                        recall.frame(minHeight: rowsHeight)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(exercise.options) { option in
                                choice(option, height: rowHeight)
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            // A long list can be scrolled past the question when the user answers.
            .id(feedback?.correct == false)
        }
    }

    private func question(height: CGFloat) -> some View {
        let wrong = feedback?.correct == false
        let face = VStack(spacing: wrong ? 10 : 16) {
            headline(exercise.prompt)
            if wrong, let answer = feedback {
                Text("正解：\(exercise.label(for: exercise.entry))").font(.title3.bold())
                if case let .usage(english, _) = exercise.entry.usageDetail() {
                    Text(english).font(.body)
                }
                let selected = answer.option
                Text(exercise.direction == .englishToChinese
                     ? "你選的「\(selected.meaning)」是 \(selected.word)。"
                     : "你選的 \(selected.word) 是「\(selected.meaning)」。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if feedback?.correct == true {
                Label("答對了", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
            } else {
                Text(exercise.direction == .englishToChinese ? "回想中文意思" : "回想英文單字")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: height)
        .exerciseSurface()
        .contentShape(Rectangle())

        return Group {
            if wrong {
                face
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("點兩下繼續練習")
                    .accessibilityAction { advance() }
                    .accessibilityFocused($feedbackFocused)
                    .onAppear { feedbackFocused = true }
            } else if feedback?.correct == true {
                face
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("答對了。\(exercise.entry.word)，\(exercise.entry.meaning)")
                    .accessibilityFocused($feedbackFocused)
                    .onAppear { feedbackFocused = true }
            } else {
                face
            }
        }
    }

    private func choice(_ option: StudyWord, height: CGFloat) -> some View {
        let correct = feedback?.exercise.entry.id == option.id
        let incorrect = !correct && feedback?.option.id == option.id
        let color: Color = correct ? .green : incorrect ? .red : .clear
        let shape = RoundedRectangle(cornerRadius: 18)
        return Button {
            select(option.id)
        } label: {
            HStack(spacing: 12) {
                Text(exercise.label(for: option))
                    .font(.title3.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if correct || incorrect {
                    Image(systemName: correct ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(color)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(Color(.secondarySystemGroupedBackground), in: shape)
            .overlay(shape.fill(color.opacity(0.1)).allowsHitTesting(false))
            .overlay(shape.strokeBorder(correct || incorrect ? color : Color(.separator),
                                        lineWidth: correct || incorrect ? 2 : 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(exercise.label(for: option))
        .accessibilityValue(correct ? "正解" : incorrect ? "你選的錯誤答案" : "")
        .accessibilityRemoveTraits(feedback == nil ? [] : .isButton)
        .allowsHitTesting(feedback == nil)
        .accessibilityRespondsToUserInteraction(feedback == nil)
    }

    private var recall: some View {
        Button("立即顯示選項") { reveal(true) }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .task(id: studying) {
                guard studying else { return }
                do { try await Task.sleep(for: delay) }
                catch { return }
                guard !Task.isCancelled else { return }
                reveal(false)
            }
    }
}

private struct CardUsage: View {
    let english: String
    let translation: String?
    let expanded: Bool
    let cardPhase: (StudyPhase) -> Void

    var body: some View {
        let usage = Text(english)
            .font(.title2)
            .lineSpacing(5)
            .fixedSize(horizontal: false, vertical: true)

        if let translation, !translation.isEmpty {
            VStack(spacing: 12) {
                Button {
                    cardPhase(expanded ? .reading : .example)
                } label: {
                    HStack(spacing: 8) {
                        usage
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? "收起中文翻譯" : "展開中文翻譯")
                if expanded {
                    Text(translation)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            usage
        }
    }
}

private struct TurningCard<Face: View>: View, Animatable {
    nonisolated var angle: Double
    let face: (Bool) -> Face

    nonisolated var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    var body: some View {
        // Swap the only mounted face edge-on, keeping its text facing the reader.
        let back = angle >= 90
        face(back)
            .rotation3DEffect(.degrees(back ? angle - 180 : angle), axis: (0, 1, 0), perspective: 0.45)
    }
}

private extension View {
    func exerciseSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        return clipShape(shape)
            .background {
                shape.fill(Color(.secondarySystemGroupedBackground))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 4)
            }
            .overlay(shape.strokeBorder(Color(.separator), lineWidth: 0.5))
    }
}
