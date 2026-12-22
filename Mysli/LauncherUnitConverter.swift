import Foundation

/// Offline physical, digital storage (SI vs IEC), and CSS unit converter for `LauncherCalculator`.
enum LauncherUnitConverter {
    private enum Family: Equatable, Sendable {
        case length
        case mass
        case temperature
        case area
        case volume
        case speed
        case duration
        case storage
        case css
    }

    private struct UnitSpec: @unchecked Sendable {
        let family: Family
        let display: String
        let converter: UnitConverter

        init(family: Family, display: String, converter: UnitConverter) {
            self.family = family
            self.display = display
            self.converter = converter
        }

        init(_ family: Family, _ unit: Dimension, display: String) {
            self.family = family
            self.display = display
            self.converter = unit.converter
        }

        func convert(_ value: Double, to target: UnitSpec) -> Double? {
            guard family == target.family else { return nil }
            let baseValue = converter.baseUnitValue(fromValue: value)
            return target.converter.value(fromBaseUnitValue: baseValue)
        }
    }

    private static let unitTable: [String: UnitSpec] = {
        var table: [String: UnitSpec] = [:]
        func add(_ keys: [String], _ spec: UnitSpec) {
            for key in keys { table[key] = spec }
        }

        // Length
        add(["mm", "millimeter", "millimeters", "millimetre", "millimetres"], UnitSpec(.length, UnitLength.millimeters, display: "mm"))
        add(["cm", "centimeter", "centimeters", "centimetre", "centimetres"], UnitSpec(.length, UnitLength.centimeters, display: "cm"))
        add(["m", "meter", "meters", "metre", "metres"], UnitSpec(.length, UnitLength.meters, display: "m"))
        add(["km", "kilometer", "kilometers", "kilometre", "kilometres"], UnitSpec(.length, UnitLength.kilometers, display: "km"))
        add(["in", "inch", "inches"], UnitSpec(.length, UnitLength.inches, display: "in"))
        add(["ft", "foot", "feet"], UnitSpec(.length, UnitLength.feet, display: "ft"))
        add(["yd", "yard", "yards"], UnitSpec(.length, UnitLength.yards, display: "yd"))
        add(["mi", "mile", "miles"], UnitSpec(.length, UnitLength.miles, display: "mi"))

        // Mass
        add(["mg", "milligram", "milligrams"], UnitSpec(.mass, UnitMass.milligrams, display: "mg"))
        add(["g", "gram", "grams"], UnitSpec(.mass, UnitMass.grams, display: "g"))
        add(["kg", "kilogram", "kilograms"], UnitSpec(.mass, UnitMass.kilograms, display: "kg"))
        add(["oz", "ounce", "ounces"], UnitSpec(.mass, UnitMass.ounces, display: "oz"))
        add(["lb", "lbs", "pound", "pounds"], UnitSpec(.mass, UnitMass.pounds, display: "lb"))

        // Temperature
        add(["c", "°c", "celsius"], UnitSpec(.temperature, UnitTemperature.celsius, display: "°C"))
        add(["f", "°f", "fahrenheit"], UnitSpec(.temperature, UnitTemperature.fahrenheit, display: "°F"))
        add(["k", "kelvin"], UnitSpec(.temperature, UnitTemperature.kelvin, display: "K"))

        // Area
        add(["m2", "sqm", "m²"], UnitSpec(.area, UnitArea.squareMeters, display: "m²"))
        add(["km2", "km²"], UnitSpec(.area, UnitArea.squareKilometers, display: "km²"))
        add(["cm2", "cm²"], UnitSpec(.area, UnitArea.squareCentimeters, display: "cm²"))
        add(["ft2", "sqft", "ft²"], UnitSpec(.area, UnitArea.squareFeet, display: "ft²"))
        add(["acre", "acres"], UnitSpec(.area, UnitArea.acres, display: "acres"))
        add(["ha", "hectare", "hectares"], UnitSpec(.area, UnitArea.hectares, display: "ha"))

        // Volume
        add(["ml", "milliliter", "milliliters", "millilitre", "millilitres"], UnitSpec(.volume, UnitVolume.milliliters, display: "ml"))
        add(["l", "liter", "liters", "litre", "litres"], UnitSpec(.volume, UnitVolume.liters, display: "L"))
        add(["gal", "gallon", "gallons"], UnitSpec(.volume, UnitVolume.gallons, display: "gal"))
        add(["cup", "cups"], UnitSpec(.volume, UnitVolume.cups, display: "cups"))
        add(["floz", "fl oz"], UnitSpec(.volume, UnitVolume.fluidOunces, display: "fl oz"))

        // Speed
        add(["m/s", "mps"], UnitSpec(.speed, UnitSpeed.metersPerSecond, display: "m/s"))
        add(["km/h", "kmh", "kph"], UnitSpec(.speed, UnitSpeed.kilometersPerHour, display: "km/h"))
        add(["mph"], UnitSpec(.speed, UnitSpeed.milesPerHour, display: "mph"))
        add(["kn", "kt", "knot", "knots"], UnitSpec(.speed, UnitSpeed.knots, display: "kn"))

        // Duration (base unit: seconds)
        add(["ms", "millisecond", "milliseconds"], UnitSpec(.duration, UnitDuration.milliseconds, display: "ms"))
        add(["s", "sec", "secs", "second", "seconds"], UnitSpec(.duration, UnitDuration.seconds, display: "s"))
        add(["min", "mins", "minute", "minutes"], UnitSpec(.duration, UnitDuration.minutes, display: "min"))
        add(["h", "hr", "hrs", "hour", "hours"], UnitSpec(.duration, UnitDuration.hours, display: "h"))
        add(["d", "day", "days"], UnitSpec(family: .duration, display: "d", converter: UnitConverterLinear(coefficient: 86_400)))
        add(["wk", "week", "weeks"], UnitSpec(family: .duration, display: "wk", converter: UnitConverterLinear(coefficient: 604_800)))

        // Information storage: explicit SI (1000) vs binary IEC (1024)
        add(["b", "byte", "bytes"], UnitSpec(.storage, UnitInformationStorage.bytes, display: "B"))
        add(["kb", "kilobyte", "kilobytes"], UnitSpec(.storage, UnitInformationStorage.kilobytes, display: "KB"))
        add(["mb", "megabyte", "megabytes"], UnitSpec(.storage, UnitInformationStorage.megabytes, display: "MB"))
        add(["gb", "gigabyte", "gigabytes"], UnitSpec(.storage, UnitInformationStorage.gigabytes, display: "GB"))
        add(["tb", "terabyte", "terabytes"], UnitSpec(.storage, UnitInformationStorage.terabytes, display: "TB"))
        add(["kib", "kibibyte", "kibibytes"], UnitSpec(.storage, UnitInformationStorage.kibibytes, display: "KiB"))
        add(["mib", "mebibyte", "mebibytes"], UnitSpec(.storage, UnitInformationStorage.mebibytes, display: "MiB"))
        add(["gib", "gibibyte", "gibibytes"], UnitSpec(.storage, UnitInformationStorage.gibibytes, display: "GiB"))
        add(["tib", "tebibyte", "tebibytes"], UnitSpec(.storage, UnitInformationStorage.tebibytes, display: "TiB"))

        // CSS (base 16 px = 1 rem, 1 pt = 4/3 px)
        add(["px"], UnitSpec(family: .css, display: "px", converter: UnitConverterLinear(coefficient: 1.0)))
        add(["rem"], UnitSpec(family: .css, display: "rem", converter: UnitConverterLinear(coefficient: 16.0)))
        add(["pt"], UnitSpec(family: .css, display: "pt", converter: UnitConverterLinear(coefficient: 4.0 / 3.0)))

        return table
    }()

    /// Sorted longest-first so suffix matching (e.g. `100km/h` -> `km/h` before `h`) picks the full unit.
    private static let unitKeysLongestFirst: [String] = unitTable.keys.sorted { $0.count > $1.count }

    static func evaluate(raw: String, lower: String, locale: Locale) -> LauncherCalculationResult? {
        // Try every whitespace-delimited "in" / "to" split (needed for queries like "10 in in cm").
        for (lhs, rhs) in LauncherCalculator.allConversionSplits(lower) {
            guard let dstUnit = unitTable[rhs] else { continue }
            guard let (value, srcUnit, note) = parseQuantity(lhs, locale: locale) else { continue }
            guard let converted = srcUnit.convert(value, to: dstUnit), converted.isFinite else {
                continue
            }
            guard let numberString = LauncherCalculator.formatNumber(converted, maxFractionDigits: 4) else {
                continue
            }
            return LauncherCalculationResult(
                kind: .unitConversion,
                expression: raw,
                formattedValue: "\(numberString) \(dstUnit.display)",
                copyValue: numberString,
                note: note
            )
        }
        return nil
    }

    private static func parseQuantity(_ text: String, locale: Locale) -> (Double, UnitSpec, note: String?)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // Check multi-word and single-word units from longest to shortest
        for key in unitKeysLongestFirst {
            guard trimmed.hasSuffix(key), trimmed.count > key.count else { continue }
            let splitIndex = trimmed.index(trimmed.endIndex, offsetBy: -key.count)
            let before = trimmed[..<splitIndex]
            guard let lastBefore = before.last else { continue }

            // Must be separated by whitespace, OR directly attached to a digit or closing paren
            let validBoundary = lastBefore == " " || (lastBefore.isASCII && lastBefore.isNumber) || lastBefore == ")"
            guard validBoundary else { continue }

            let exprText = before.trimmingCharacters(in: .whitespaces)
            guard !exprText.isEmpty else { continue }
            guard let parsed = LauncherExpressionParser.evaluate(exprText, requireOperation: false, locale: locale) else { continue }
            guard !parsed.usedPercentage else { continue }
            guard let spec = unitTable[key] else { continue }
            return (parsed.value, spec, parsed.note)
        }
        return nil
    }
}
