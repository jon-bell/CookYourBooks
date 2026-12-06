import Foundation

/// Wire-contract JSON serializer/deserializer for `recipes.ingredients` and
/// `recipes.instructions`, byte-compatible with `packages/db/src/recipeJson.ts`.
public enum RecipeJSONCodec {
    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static let decoder = JSONDecoder()

    public static func encodeIngredients(_ ingredients: [Ingredient]) -> String {
        guard let data = try? encoder.encode(ingredients),
              let str = String(data: data, encoding: .utf8)
        else { return "[]" }
        return str
    }

    public static func encodeInstructions(_ instructions: [Instruction]) -> String {
        guard let data = try? encoder.encode(instructions),
              let str = String(data: data, encoding: .utf8)
        else { return "[]" }
        return str
    }

    /// Tolerant decoder: malformed or empty JSON yields `[]` without throwing.
    public static func decodeIngredients(from json: String?) -> [Ingredient] {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return [] }
        if let decoded = try? decoder.decode([Ingredient].self, from: data) {
            return decoded
        }
        // Tolerant per-element fallback if a single entry is malformed.
        guard let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            return []
        }
        return arr.compactMap { elem -> Ingredient? in
            guard JSONSerialization.isValidJSONObject(elem),
                  let elemData = try? JSONSerialization.data(withJSONObject: elem),
                  let ing = try? decoder.decode(Ingredient.self, from: elemData)
            else { return nil }
            return ing
        }
    }

    /// Tolerant decoder: malformed or empty JSON yields `[]` without throwing.
    public static func decodeInstructions(from json: String?) -> [Instruction] {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return [] }
        if let decoded = try? decoder.decode([Instruction].self, from: data) {
            return decoded
        }
        guard let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            return []
        }
        return arr.compactMap { elem -> Instruction? in
            guard JSONSerialization.isValidJSONObject(elem),
                  let elemData = try? JSONSerialization.data(withJSONObject: elem),
                  let step = try? decoder.decode(Instruction.self, from: elemData)
            else { return nil }
            return step
        }
    }
}
