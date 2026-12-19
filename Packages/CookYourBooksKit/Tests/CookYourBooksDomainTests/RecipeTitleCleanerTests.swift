import CookYourBooksDomain
import Foundation
import Testing

@Suite("RecipeTitleCleaner")
struct RecipeTitleCleanerTests {
    @Test("Trims and collapses whitespace")
    func whitespace() {
        #expect(RecipeTitleCleaner.clean("   Roast   Chicken  ") == "Roast Chicken")
        #expect(RecipeTitleCleaner.clean("Pasta\twith\n  Garlic") == "Pasta with Garlic")
        #expect(RecipeTitleCleaner.clean("   ") == "")
    }

    @Test("Strips stray trailing periods and colons")
    func trailingPunctuation() {
        #expect(RecipeTitleCleaner.clean("ROAST CHICKEN.") == "Roast Chicken")
        #expect(RecipeTitleCleaner.clean("Sauce Béarnaise:") == "Sauce Béarnaise")
        #expect(RecipeTitleCleaner.clean("Garlic Bread . : ") == "Garlic Bread")
        #expect(RecipeTitleCleaner.clean("...") == "...")
    }

    @Test("Converts ALL-CAPS titles to clean Title Case")
    func allCaps() {
        #expect(RecipeTitleCleaner.clean("ROASTED GARLIC CHICKEN") == "Roasted Garlic Chicken")
        #expect(RecipeTitleCleaner.clean("CHICKEN AND DUMPLINGS") == "Chicken and Dumplings")
        #expect(RecipeTitleCleaner.clean("A TALE OF TWO SOUPS") == "A Tale of Two Soups")
        #expect(RecipeTitleCleaner.clean("WHAT TO DO WITH LEFTOVERS IN") == "What to Do with Leftovers In")
        #expect(RecipeTitleCleaner.clean("CRÈME BRÛLÉE") == "Crème Brûlée")
        #expect(RecipeTitleCleaner.clean("COQ AU VIN") == "Coq au Vin")
        #expect(RecipeTitleCleaner.clean("SPAGHETTI AGLIO E OLIO") == "Spaghetti Aglio e Olio")
        #expect(RecipeTitleCleaner.clean("PÂTÉ DE CAMPAGNE") == "Pâté de Campagne")
        #expect(RecipeTitleCleaner.clean("POULET À LA CRÈME") == "Poulet à la Crème")
        #expect(RecipeTitleCleaner.clean("PASTA ALLA NORMA DI CASA") == "Pasta Alla Norma di Casa")
    }

    @Test("Converts all-lowercase titles to clean Title Case")
    func allLowercase() {
        #expect(RecipeTitleCleaner.clean("chocolate chip cookies") == "Chocolate Chip Cookies")
        #expect(RecipeTitleCleaner.clean("mac and cheese") == "Mac and Cheese")
        #expect(RecipeTitleCleaner.clean("spaghetti aglio e olio") == "Spaghetti Aglio e Olio")
        #expect(RecipeTitleCleaner.clean("crème brûlée.") == "Crème Brûlée")
    }

    @Test("Capitalizes small words after colons, dashes, slashes, and opening parentheses")
    func punctuationContext() {
        #expect(RecipeTitleCleaner.clean("ROASTED CARROTS: A SIMPLE SIDE") == "Roasted Carrots: A Simple Side")
        #expect(RecipeTitleCleaner.clean("TOMATO SOUP — THE CLASSIC") == "Tomato Soup — The Classic")
        #expect(RecipeTitleCleaner.clean("CHICKEN - A WEEKNIGHT FAVORITE") == "Chicken - A Weeknight Favorite")
        #expect(RecipeTitleCleaner.clean("GREEN SALAD (WITH LEMON DRESSING)") == "Green Salad (With Lemon Dressing)")
        #expect(RecipeTitleCleaner.clean("SOUP—A CLASSIC") == "Soup—A Classic")
        #expect(RecipeTitleCleaner.clean("PASTA:THE BASICS") == "Pasta:The Basics")
    }

    @Test("Handles hyphens, apostrophes, and ordinals cleanly")
    func hyphensAndApostrophes() {
        #expect(RecipeTitleCleaner.clean("PAN-SEARED SALMON") == "Pan-Seared Salmon")
        #expect(RecipeTitleCleaner.clean("15-MINUTE PASTA") == "15-Minute Pasta")
        #expect(RecipeTitleCleaner.clean("MAMA'S MEATLOAF") == "Mama's Meatloaf")
        #expect(RecipeTitleCleaner.clean("GRANDMA’S APPLE PIE") == "Grandma’s Apple Pie")
        #expect(RecipeTitleCleaner.clean("DON'T PANIC CHILI") == "Don't Panic Chili")
        #expect(RecipeTitleCleaner.clean("DUCK À L'ORANGE") == "Duck à L'Orange")
        #expect(RecipeTitleCleaner.clean("S'MORES PIE") == "S'mores Pie")
        #expect(RecipeTitleCleaner.clean("1ST PLACE CHILI") == "1st Place Chili")
    }

    @Test("Leaves already-sensible mixed-case titles alone except whitespace/stray punctuation")
    func preservesMixedCase() {
        #expect(RecipeTitleCleaner.clean("Coq au Vin") == "Coq au Vin")
        #expect(RecipeTitleCleaner.clean("  BBQ Ribs.  ") == "BBQ Ribs")
        #expect(RecipeTitleCleaner.clean("BLT Sandwich:") == "BLT Sandwich")
        #expect(RecipeTitleCleaner.clean("Phở Bò") == "Phở Bò")
        #expect(RecipeTitleCleaner.clean("Mac & Cheese") == "Mac & Cheese")
        #expect(RecipeTitleCleaner.clean("12345") == "12345")
    }

    @Test("proposals returns only recipes whose title changes")
    func proposals() {
        let result = RecipeTitleCleaner.proposals(for: [
            (id: "1", title: "ROAST CHICKEN."),
            (id: "2", title: "Already Clean Title"),
            (id: "3", title: "  garlic   bread "),
            (id: "4", title: "   "),
        ])
        #expect(result == [
            RecipeTitleCleanupProposal(id: "1", currentTitle: "ROAST CHICKEN.", suggestedTitle: "Roast Chicken"),
            RecipeTitleCleanupProposal(id: "3", currentTitle: "  garlic   bread ", suggestedTitle: "Garlic Bread"),
        ])
    }
}
