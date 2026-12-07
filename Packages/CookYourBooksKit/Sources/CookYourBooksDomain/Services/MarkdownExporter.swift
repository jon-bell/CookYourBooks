import Foundation

public enum MarkdownExporter {
    public static func export(_ recipe: Recipe) -> String {
        var lines: [String] = ["# \(recipe.title)", ""]
        if let servings = recipe.servings {
            lines.append("**Servings:** \(servings.formatted)")
            lines.append("")
        }
        lines.append("## Ingredients")
        for ing in recipe.ingredients {
            let prep = ing.preparation.map { ", \($0)" } ?? ""
            if ing.isMeasured, let qty = ing.quantity {
                lines.append("- \(qty.formatted) \(ing.name)\(prep)")
            } else {
                lines.append("- \(ing.name)\(prep)")
            }
        }
        lines.append("")
        lines.append("## Instructions")
        for step in recipe.instructions {
            lines.append("\(step.stepNumber). \(step.text)")
        }
        return lines.joined(separator: "\n")
    }
}
