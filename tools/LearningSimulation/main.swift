// From the repository root, use the macOS SDK and the same Foundation models as the app:
// xcrun swiftc -O -D LEARNING_SIMULATION Lexvane/{Study,SQLiteProbeStore,DailyPlan,Exercise,Memory,Personalization,Duration,Planning,Exams,Insights,Forecast}.swift LexvaneTests/Simulation.swift tools/LearningSimulation/main.swift -o .agent/learning-simulation
// .agent/learning-simulation
import Foundation

do {
    if CommandLine.arguments.count == 1 {
        try LearningSimulation.runLong()
    } else {
        let seeds = CommandLine.arguments.dropFirst().compactMap { UInt64($0) }
        guard seeds.count == CommandLine.arguments.count - 1, Set(seeds).count == seeds.count else {
            FileHandle.standardError.write(Data("Expected distinct unsigned integer seeds.\n".utf8))
            exit(EXIT_FAILURE)
        }
        try LearningSimulation.runLong(seeds: seeds)
    }
} catch {
    FileHandle.standardError.write(Data("Learning simulation failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
