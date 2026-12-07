import Foundation

public struct ShoppingItem: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let aggregated: Bool
    public let quantityText: String
    public let sourceRecipeIds: [String]

    public init(name: String, aggregated: Bool, quantityText: String, sourceRecipeIds: [String]) {
        self.id = "\(name.lowercased())|\(quantityText)"
        self.name = name
        self.aggregated = aggregated
        self.quantityText = quantityText
        self.sourceRecipeIds = sourceRecipeIds
    }
}

public struct ShoppingList: Sendable, Codable, Hashable {
    public let measured: [ShoppingItem]
    public let uncountable: [ShoppingItem]

    public init(measured: [ShoppingItem], uncountable: [ShoppingItem]) {
        self.measured = measured
        self.uncountable = uncountable
    }

    public static func build(from recipes: [Recipe]) -> ShoppingList {
        struct MeasuredAccum {
            let name: String
            let unit: String
            var amount: Double
            var recipeIds: Set<String>
            var count: Int
        }
        struct VagueAccum {
            let name: String
            var recipeIds: Set<String>
            var count: Int
        }

        var measuredByKey: [String: MeasuredAccum] = [:]
        var vagueByKey: [String: VagueAccum] = [:]

        for recipe in recipes {
            for ing in recipe.ingredients {
                if ing.isMeasured, let qty = ing.quantity {
                    let unit = qty.unit
                    let key = "\(ing.name.lowercased())|\(unit)"
                    let amt = qty.numericValue
                    if var existing = measuredByKey[key] {
                        existing.amount += amt
                        existing.recipeIds.insert(recipe.id)
                        existing.count += 1
                        measuredByKey[key] = existing
                    } else {
                        measuredByKey[key] = MeasuredAccum(
                            name: ing.name,
                            unit: unit,
                            amount: amt,
                            recipeIds: [recipe.id],
                            count: 1
                        )
                    }
                } else {
                    let key = ing.name.lowercased()
                    if var existing = vagueByKey[key] {
                        existing.recipeIds.insert(recipe.id)
                        existing.count += 1
                        vagueByKey[key] = existing
                    } else {
                        vagueByKey[key] = VagueAccum(
                            name: ing.name,
                            recipeIds: [recipe.id],
                            count: 1
                        )
                    }
                }
            }
        }

        let measuredItems = measuredByKey.values.map { a -> ShoppingItem in
            let rounded = (a.amount * 100).rounded() / 100
            let numStr = Quantity.formatNumber(rounded)
            let text = a.unit.isEmpty ? numStr : "\(numStr) \(a.unit)"
            return ShoppingItem(
                name: a.name,
                aggregated: a.count > 1,
                quantityText: text,
                sourceRecipeIds: Array(a.recipeIds).sorted()
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let uncountableItems = vagueByKey.values.map { a -> ShoppingItem in
            ShoppingItem(
                name: a.name,
                aggregated: a.count > 1,
                quantityText: "as needed",
                sourceRecipeIds: Array(a.recipeIds).sorted()
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        return ShoppingList(measured: measuredItems, uncountable: uncountableItems)
    }
}
