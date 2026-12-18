// From the repository root, use the macOS SDK and the same Foundation models as the app:
// xcrun swiftc -O -D LEARNING_SIMULATION Lexvane/{Study,SQLiteProbeStore,DailyPlan,Exercise,Memory,Personalization,Duration,Planning,Exams,Insights,Forecast}.swift LexvaneTests/Simulation.swift tools/LearningSimulation/main.swift -o .agent/learning-simulation
// .agent/learning-simulation
import Foundation

do {
    try LearningSimulation.runLong()
} catch {
    FileHandle.standardError.write(Data("Learning simulation failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
