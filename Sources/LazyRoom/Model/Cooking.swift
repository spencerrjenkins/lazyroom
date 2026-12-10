import Foundation

/// What you can carry in your basket: straight from the fridge, or chopped at a counter.
enum Ingredient: String, Codable, CaseIterable, Identifiable {
    case egg, cheese, bread, butter, milk, flour, tomato, onion, potato, mushroom, chicken, fish, pasta, rice, chocolate
    case choppedTomato, choppedOnion, choppedPotato, choppedMushroom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .egg: return "Egg"
        case .cheese: return "Cheese"
        case .bread: return "Bread"
        case .butter: return "Butter"
        case .milk: return "Milk"
        case .flour: return "Flour"
        case .tomato: return "Tomato"
        case .onion: return "Onion"
        case .potato: return "Potato"
        case .mushroom: return "Mushroom"
        case .chicken: return "Chicken"
        case .fish: return "Fish"
        case .pasta: return "Pasta"
        case .rice: return "Rice"
        case .chocolate: return "Chocolate"
        case .choppedTomato: return "Chopped tomato"
        case .choppedOnion: return "Chopped onion"
        case .choppedPotato: return "Chopped potato"
        case .choppedMushroom: return "Sliced mushroom"
        }
    }

    var emoji: String {
        switch self {
        case .egg: return "🥚"
        case .cheese: return "🧀"
        case .bread: return "🍞"
        case .butter: return "🧈"
        case .milk: return "🥛"
        case .flour: return "🌾"
        case .tomato, .choppedTomato: return "🍅"
        case .onion, .choppedOnion: return "🧅"
        case .potato, .choppedPotato: return "🥔"
        case .mushroom, .choppedMushroom: return "🍄"
        case .chicken: return "🍗"
        case .fish: return "🐟"
        case .pasta: return "🍝"
        case .rice: return "🍚"
        case .chocolate: return "🍫"
        }
    }

    /// In the fridge (the rest only exist after chopping).
    var inFridge: Bool { chopped == nil ? !isChopped : true }
    var isChopped: Bool { self == .choppedTomato || self == .choppedOnion || self == .choppedPotato || self == .choppedMushroom }

    /// What a cutting board turns it into.
    var chopped: Ingredient? {
        switch self {
        case .tomato: return .choppedTomato
        case .onion: return .choppedOnion
        case .potato: return .choppedPotato
        case .mushroom: return .choppedMushroom
        default: return nil
        }
    }
}

enum DishKind: String, Codable, CaseIterable, Identifiable {
    case scrambledEggs, omelette, grilledCheese, tomatoSoup, fries, mashedPotatoes, pastaPomodoro, macAndCheese
    case friedRice, mushroomRisotto, pancakes, chocolateCake, roastChicken, fishAndChips, hotCocoa, pizza
    case mysteryStew

    var id: String { rawValue }

    var label: String {
        switch self {
        case .scrambledEggs: return "Scrambled eggs"
        case .omelette: return "Omelette"
        case .grilledCheese: return "Grilled cheese"
        case .tomatoSoup: return "Tomato soup"
        case .fries: return "Fries"
        case .mashedPotatoes: return "Mashed potatoes"
        case .pastaPomodoro: return "Pasta pomodoro"
        case .macAndCheese: return "Mac & cheese"
        case .friedRice: return "Fried rice"
        case .mushroomRisotto: return "Mushroom risotto"
        case .pancakes: return "Pancakes"
        case .chocolateCake: return "Chocolate cake"
        case .roastChicken: return "Roast chicken"
        case .fishAndChips: return "Fish & chips"
        case .hotCocoa: return "Hot cocoa"
        case .pizza: return "Pizza"
        case .mysteryStew: return "Mystery stew"
        }
    }

    var emoji: String {
        switch self {
        case .scrambledEggs: return "🍳"
        case .omelette: return "🥚"
        case .grilledCheese: return "🥪"
        case .tomatoSoup: return "🍅"
        case .fries: return "🍟"
        case .mashedPotatoes: return "🥔"
        case .pastaPomodoro: return "🍝"
        case .macAndCheese: return "🧀"
        case .friedRice: return "🍚"
        case .mushroomRisotto: return "🍄"
        case .pancakes: return "🥞"
        case .chocolateCake: return "🍰"
        case .roastChicken: return "🍗"
        case .fishAndChips: return "🐟"
        case .hotCocoa: return "☕️"
        case .pizza: return "🍕"
        case .mysteryStew: return "🫕"
        }
    }

    /// Everything that has to be in the pot (mystery stew is whatever doesn't match a recipe).
    var ingredients: [Ingredient] {
        switch self {
        case .scrambledEggs: return [.egg, .butter]
        case .omelette: return [.egg, .cheese, .choppedOnion]
        case .grilledCheese: return [.bread, .cheese, .butter]
        case .tomatoSoup: return [.choppedTomato, .choppedOnion, .milk]
        case .fries: return [.choppedPotato, .butter]
        case .mashedPotatoes: return [.potato, .butter, .milk]
        case .pastaPomodoro: return [.pasta, .choppedTomato]
        case .macAndCheese: return [.pasta, .cheese, .milk]
        case .friedRice: return [.rice, .egg, .choppedOnion]
        case .mushroomRisotto: return [.rice, .choppedMushroom, .butter]
        case .pancakes: return [.flour, .egg, .milk]
        case .chocolateCake: return [.flour, .egg, .chocolate]
        case .roastChicken: return [.chicken, .choppedPotato]
        case .fishAndChips: return [.fish, .flour, .choppedPotato]
        case .hotCocoa: return [.milk, .chocolate]
        case .pizza: return [.flour, .choppedTomato, .cheese]
        case .mysteryStew: return []
        }
    }

    /// Seconds on the stove until it's done.
    var cookSeconds: Double {
        switch self {
        case .hotCocoa, .scrambledEggs: return 8
        case .omelette, .grilledCheese, .pancakes, .pastaPomodoro: return 12
        case .fries, .friedRice, .macAndCheese, .tomatoSoup, .mashedPotatoes: return 15
        case .mushroomRisotto, .fishAndChips, .pizza: return 18
        case .chocolateCake, .roastChicken: return 24
        case .mysteryStew: return 10
        }
    }

    var mainColor: RGB {
        switch self {
        case .scrambledEggs, .omelette: return RGB(hex: 0xF7D65A)
        case .grilledCheese, .pancakes, .fishAndChips: return RGB(hex: 0xD99A4A)
        case .tomatoSoup, .pastaPomodoro, .pizza: return RGB(hex: 0xD6452B)
        case .fries: return RGB(hex: 0xF2C14E)
        case .mashedPotatoes: return RGB(hex: 0xF2E8C8)
        case .macAndCheese: return RGB(hex: 0xF3B72E)
        case .friedRice: return RGB(hex: 0xE3C27F)
        case .mushroomRisotto: return RGB(hex: 0xCDBB95)
        case .chocolateCake, .hotCocoa: return RGB(hex: 0x5A3420)
        case .roastChicken: return RGB(hex: 0xB7702D)
        case .mysteryStew: return RGB(hex: 0x6F8A3A)
        }
    }

    var toppingColor: RGB {
        switch self {
        case .pancakes: return RGB(hex: 0xF4E08A)
        case .pizza: return RGB(hex: 0xF5D76E)
        case .chocolateCake, .hotCocoa: return RGB(hex: 0xF6F0E6)
        case .tomatoSoup, .pastaPomodoro: return RGB(hex: 0x5DA84A)
        case .mysteryStew: return RGB(hex: 0xB65CE0)
        default: return mainColor.scaled(1.2)
        }
    }

    /// The dish these exact ingredients make, whatever order they went in.
    static func match(_ contents: [Ingredient]) -> DishKind {
        let sorted = contents.map(\.rawValue).sorted()
        return allCases.first { $0 != .mysteryStew && $0.ingredients.map(\.rawValue).sorted() == sorted } ?? .mysteryStew
    }
}

enum DishQuality: String, Codable { case undercooked, perfect, burnt }

struct Dish: Codable, Equatable {
    var kind: DishKind
    var quality: DishQuality

    var label: String {
        switch quality {
        case .undercooked: return "Undercooked " + kind.label.lowercased()
        case .perfect: return kind.label
        case .burnt: return "Charred " + kind.label.lowercased()
        }
    }

    /// What you say when you eat it.
    var eatLine: String {
        switch quality {
        case .perfect: return kind == .mysteryStew ? "…it's moving, but in a good way." : "Mmm! \(kind.emoji) \(kind.label)!"
        case .undercooked: return "Crunchy… was it supposed to be crunchy?"
        case .burnt: return "*cough* Delicious charcoal."
        }
    }
}

/// One stove's pot, as the host broadcasts it. Times are relative, like races.
struct StoveState: Codable, Equatable {
    var contents: [Ingredient] = []
    var cooking: DishKind? = nil      // nil: still adding things
    var elapsed: Double = 0           // seconds on the heat when this was sent
    var chef: String = ""

    var total: Double { cooking?.cookSeconds ?? 0 }
    var burnsAt: Double { total * 2 }

    func quality(at t: Double) -> DishQuality { t < total * 0.6 ? .undercooked : (t < burnsAt ? .perfect : .burnt) }
}

let kBasketSize = 6
let kPotSize = 5
let kKitchenReach: Float = 3.2
