import Foundation

let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let pack = try VocabularyPack.decode(data)
let index = try JSONEncoder().encode(VocabularyIndex(pack))
try index.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
print(VocabularyIndex.digest(data, index))
