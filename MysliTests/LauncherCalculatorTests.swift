import XCTest
@testable import Mysli

final class LauncherCalculatorTests: XCTestCase {
    private static let helsinki = TimeZone(identifier: "Europe/Helsinki")!
    private static let utc = TimeZone(secondsFromGMT: 0)!

    /// Fixed instant: 2026-12-15 12:00:00 UTC (14:00 in Europe/Helsinki, ISO week 51).
    private static let fixedDate: Date = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12, minute: 0, second: 0))!
    }()

    private func makeCalculator(
        now: Date = LauncherCalculatorTests.fixedDate,
        localTimeZone: TimeZone = LauncherCalculatorTests.helsinki,
        locale: String = "fi_FI"
    ) -> LauncherCalculator {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = localTimeZone
        return LauncherCalculator(now: { now }, calendar: cal, localTimeZone: localTimeZone,
                                  locale: Locale(identifier: locale))
    }

    // MARK: - Strict Non-Triggers

    func testNonTriggersReturnNil() {
        let calc = makeCalculator()
        let nonTriggers = [
            "",
            "   ",
            "2048",
            "42",
            "3.14",
            "12,5",
            "-42",
            "(42)",
            "1password",
            "2fa",
            "4k",
            "1080p",
            "hello",
            "safari",
            "pi",
            "e",
            "sqrt",
            "log",
            "sin",
            "today",
            "week",
            "20%",
            "10 km",
            "72 F",
            "14:00",
            "2pm",
            "10 km in kg",
            "24 px in kg",
            "5 c in m",
            "1 / 0",
            "0 / 0",
            "5 % 0",
            "sqrt(-1)",
            "ln(0)",
            "log(-5)",
            "10 ^ 1000",
            "(-2) ^ 0.5",
            "0x",
            "0b102",
            "0o89",
            "1 + 2 foo",
            "time in atlantis",
            "14:00 EST in atlantis",
            "25:00 in London",
            "13pm in London",
            "days until 2026-02-30",
            "days until 2026-02-29",
            "days until +202-12-15",
            "days until +2026-12-15",
            "days until +1.12.2026",
            "days until notadate",
            "today + 5 bananas",
            "2e",
            "1e5",
            "((42))",
            "2026-12-22",
            "22-12-2026",
            "2026/12/22",
            "555-1234",
            "555-123-4567",
            "+1-555-123-4567",
            "040-1234567",
            "1,00,000 * 2",
            String(repeating: "(", count: 100) + "1+1" + String(repeating: ")", count: 100),
        ]

        for query in nonTriggers {
            XCTAssertNil(calc.evaluate(query), "Expected nil for non-trigger query: \(query)")
        }
    }

    // MARK: - Arithmetic

    func testArithmeticPrecedenceAndParentheses() {
        let calc = makeCalculator()

        let basic = calc.evaluate("2 + 3 * 4")
        XCTAssertEqual(basic?.kind, .arithmetic)
        XCTAssertEqual(basic?.formattedValue, "14")
        XCTAssertEqual(basic?.copyValue, "14")

        XCTAssertEqual(calc.evaluate("(2 + 3) * 4")?.copyValue, "20")
        XCTAssertEqual(calc.evaluate("10 - 3 - 2")?.copyValue, "5")
        XCTAssertEqual(calc.evaluate("20 / 4 / 2")?.copyValue, "2.5")
        XCTAssertEqual(calc.evaluate("10 % 3")?.copyValue, "1")
        // Right-associative exponentiation: 2^(3^2) = 2^9 = 512
        XCTAssertEqual(calc.evaluate("2 ^ 3 ^ 2")?.copyValue, "512")
    }

    func testArithmeticUnaryMinusAndNegativeExponents() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("-2 ^ 2")?.copyValue, "-4")
        XCTAssertEqual(calc.evaluate("(-2) ^ 2")?.copyValue, "4")
        XCTAssertEqual(calc.evaluate("2 ^ -3")?.copyValue, "0.125")
        XCTAssertEqual(calc.evaluate("3 + -2")?.copyValue, "1")
        XCTAssertEqual(calc.evaluate("-(2 + 3)")?.copyValue, "-5")
    }

    func testArithmeticFunctionsAndConstants() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("sqrt(144)")?.copyValue, "12")
        XCTAssertEqual(calc.evaluate("abs(-7.5)")?.copyValue, "7.5")
        XCTAssertEqual(calc.evaluate("round(3.6)")?.copyValue, "4")
        XCTAssertEqual(calc.evaluate("floor(3.9)")?.copyValue, "3")
        XCTAssertEqual(calc.evaluate("ceil(3.1)")?.copyValue, "4")
        XCTAssertEqual(calc.evaluate("sin(pi)")?.copyValue, "0")
        XCTAssertEqual(calc.evaluate("cos(0)")?.copyValue, "1")
        XCTAssertEqual(calc.evaluate("tan(0)")?.copyValue, "0")
        XCTAssertEqual(calc.evaluate("log(1000)")?.copyValue, "3")
        XCTAssertEqual(calc.evaluate("ln(e)")?.copyValue, "1")
        XCTAssertEqual(calc.evaluate("round(2 * pi * 100)")?.copyValue, "628")
    }

    func testArithmeticFinnishDecimalCommaAndFloatingPointCleanup() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("12,5 * 2")?.copyValue, "25")
        XCTAssertEqual(calc.evaluate("0,1 + 0,2")?.copyValue, "0.3")
        XCTAssertEqual(calc.evaluate("0.1 + 0.2")?.copyValue, "0.3")
        XCTAssertEqual(calc.evaluate("1000000000000.1 + 0.2")?.copyValue, "1000000000000.3")
        XCTAssertEqual(calc.evaluate("10000000000000.1 + 0.2")?.copyValue, "10000000000000.3")
    }

    func testSubtractionStillWorksWhenItDoesNotLookLikeADateOrAPhoneNumber() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("100-20")?.copyValue, "80")
        XCTAssertEqual(calc.evaluate("2026 - 12 - 22")?.copyValue, "1992")
        XCTAssertEqual(calc.evaluate("555 - 1234")?.copyValue, "-679")
    }

    func testCommaBeforeThreeDigitsFollowsTheNumberFormatOfTheMac() {
        let american = makeCalculator(locale: "en_US")
        XCTAssertEqual(american.evaluate("1,000 * 3")?.copyValue, "3000")
        XCTAssertEqual(american.evaluate("12,5 * 4")?.copyValue, "50")
        XCTAssertEqual(american.evaluate("0,125 * 8")?.copyValue, "1")
        XCTAssertEqual(american.evaluate("1,000 m in km")?.copyValue, "1")

        let finnish = makeCalculator(locale: "fi_FI")
        XCTAssertEqual(finnish.evaluate("1,000 * 3")?.copyValue, "3")
        XCTAssertNil(finnish.evaluate("1,000 * 3")?.note)

        // More than one comma, or a dot after it, can only be a thousands separator.
        XCTAssertEqual(finnish.evaluate("1,000,000 * 3")?.copyValue, "3000000")
        XCTAssertEqual(finnish.evaluate("1,234.5 * 2")?.copyValue, "2469")
    }

    func testAnUnclearCommaNumberShowsHowItWasRead() {
        // Swiss German groups with ’ and has a decimal point, so it says nothing about a comma.
        let swiss = makeCalculator(locale: "de_CH")

        let result = swiss.evaluate("1,250 * 4")
        XCTAssertEqual(result?.copyValue, "5")
        XCTAssertEqual(result?.note, "1,250 read as 1.25")
        XCTAssertNil(swiss.evaluate("12,5 * 4")?.note)
    }

    func testLargeIntegersKeepEachDigit() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("123456789*987654321")?.copyValue, "121932631112635269")
        XCTAssertEqual(calc.evaluate("2^64")?.copyValue, "18446744073709551616")
        XCTAssertEqual(calc.evaluate("-(9007199254740993 + 2)")?.copyValue, "-9007199254740995")
        XCTAssertEqual(calc.evaluate("121932631112635269 / 987654321")?.copyValue, "123456789")
        XCTAssertEqual(calc.evaluate("121932631112635269 % 10")?.copyValue, "9")
        XCTAssertEqual(calc.evaluate("7 / 2")?.copyValue, "3.5")
        // Past 38 digits the result is rounded, not wrong.
        XCTAssertEqual(calc.evaluate("10^30 * 10^30")?.copyValue, "1e+60")
    }

    func testTimeZoneIsReadAtEachCalculation() {
        nonisolated(unsafe) var zone = Self.helsinki
        let calc = LauncherCalculator(now: { Self.fixedDate }, localTimeZone: zone)
        XCTAssertEqual(calc.evaluate("now in here")?.copyValue, "14:00")

        zone = Self.utc
        XCTAssertEqual(calc.evaluate("now in here")?.copyValue, "12:00")
    }

    func testSmallNumberScientificThresholdAndUnicodeMinus() throws {
        let calc = makeCalculator()

        // Values in [1e-9, 1e-8) switch to scientific notation rather than rounding down to "0".
        let oneByteInGB = try XCTUnwrap(calc.evaluate("1 B in GB"))
        XCTAssertNotEqual(oneByteInGB.formattedValue, "0 GB")
        XCTAssertEqual(oneByteInGB.copyValue, "1e-09")
        XCTAssertEqual(oneByteInGB.formattedValue, "1e-09 GB")

        let fourNano = try XCTUnwrap(calc.evaluate("4 / 1000000000"))
        XCTAssertNotEqual(fourNano.copyValue, "0")
        XCTAssertEqual(fourNano.copyValue, "4e-09")

        XCTAssertEqual(calc.evaluate("1 / 100000000")?.copyValue, "0.00000001")

        // Unicode minus "−" in base conversions and scientific exponents.
        XCTAssertEqual(calc.evaluate("−0xff")?.formattedValue, "-255")
        XCTAssertEqual(calc.evaluate("−255 in hex")?.formattedValue, "-0xFF")
        XCTAssertEqual(calc.evaluate("−42 in bin")?.formattedValue, "-0b101010")
        XCTAssertEqual(calc.evaluate("1e−3 * 1000")?.copyValue, "1")
        XCTAssertEqual(calc.evaluate("2 * 5e−2")?.copyValue, "0.1")
    }

    // MARK: - Percentages

    func testPercentages() {
        let calc = makeCalculator()

        let ofResult = calc.evaluate("20% of 450")
        XCTAssertEqual(ofResult?.kind, .percentage)
        XCTAssertEqual(ofResult?.formattedValue, "90")
        XCTAssertEqual(ofResult?.copyValue, "90")

        let addResult = calc.evaluate("450 + 24%")
        XCTAssertEqual(addResult?.kind, .percentage)
        XCTAssertEqual(addResult?.formattedValue, "558")

        let subResult = calc.evaluate("450 - 15%")
        XCTAssertEqual(subResult?.kind, .percentage)
        XCTAssertEqual(subResult?.formattedValue, "382.5")

        let commaAdd = calc.evaluate("450,5 + 24%")
        XCTAssertEqual(commaAdd?.kind, .percentage)
        XCTAssertEqual(commaAdd?.formattedValue, "558.62")

        let commaOf = calc.evaluate("12,5% of 80")
        XCTAssertEqual(commaOf?.kind, .percentage)
        XCTAssertEqual(commaOf?.formattedValue, "10")

        XCTAssertEqual(calc.evaluate("(200 + 250) + 24%")?.formattedValue, "558")
        XCTAssertEqual(calc.evaluate("20% of (200 + 250)")?.formattedValue, "90")
        XCTAssertEqual(calc.evaluate("20% * 450")?.formattedValue, "90")
        XCTAssertEqual(calc.evaluate("450 * 20%")?.formattedValue, "90")
    }

    func testPercentOfIsOneTermOfALongerCalculation() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("10 + 20% of 50")?.copyValue, "20")
        XCTAssertEqual(calc.evaluate("100 - 20% of 50")?.copyValue, "90")
        XCTAssertEqual(calc.evaluate("50% of 200 + 10")?.copyValue, "110")
        XCTAssertEqual(calc.evaluate("50% of 20% of 200")?.copyValue, "20")
        XCTAssertEqual(calc.evaluate("100 + 20%")?.copyValue, "120")
        XCTAssertNil(calc.evaluate("20% of"))
        XCTAssertNil(calc.evaluate("20% of 50%"))
    }

    // MARK: - Base Conversions

    func testBaseConversions() {
        let calc = makeCalculator()

        let hexToDec = calc.evaluate("0xff in dec")
        XCTAssertEqual(hexToDec?.kind, .baseConversion)
        XCTAssertEqual(hexToDec?.formattedValue, "255")
        XCTAssertEqual(hexToDec?.copyValue, "255")

        XCTAssertEqual(calc.evaluate("0xff to dec")?.formattedValue, "255")
        XCTAssertEqual(calc.evaluate("255 in hex")?.formattedValue, "0xFF")
        XCTAssertEqual(calc.evaluate("42 in bin")?.formattedValue, "0b101010")
        XCTAssertEqual(calc.evaluate("0b101010 in dec")?.formattedValue, "42")
        XCTAssertEqual(calc.evaluate("0o755 in dec")?.formattedValue, "493")
        XCTAssertEqual(calc.evaluate("493 in oct")?.formattedValue, "0o755")

        // Bare prefixed literals are unambiguous
        let bareHex = calc.evaluate("0xff")
        XCTAssertEqual(bareHex?.kind, .baseConversion)
        XCTAssertEqual(bareHex?.formattedValue, "255")

        let bareBin = calc.evaluate("0b1010")
        XCTAssertEqual(bareBin?.kind, .baseConversion)
        XCTAssertEqual(bareBin?.formattedValue, "10")

        let bareOct = calc.evaluate("0o755")
        XCTAssertEqual(bareOct?.kind, .baseConversion)
        XCTAssertEqual(bareOct?.formattedValue, "493")
    }

    // MARK: - Unit Conversions

    func testUnitConversionsTemperatureAndLength() throws {
        let calc = makeCalculator()

        let fToC = try XCTUnwrap(calc.evaluate("72 F in C"))
        XCTAssertEqual(fToC.kind, .unitConversion)
        XCTAssertEqual(Double(fToC.copyValue) ?? 0, 22.2222, accuracy: 0.001)
        XCTAssertTrue(fToC.formattedValue.hasSuffix("°C"))

        let cToF = try XCTUnwrap(calc.evaluate("0 C in F"))
        XCTAssertEqual(cToF.formattedValue, "32 °F")
        XCTAssertEqual(cToF.copyValue, "32")

        XCTAssertEqual(calc.evaluate("-40 C in F")?.formattedValue, "-40 °F")
        XCTAssertEqual(calc.evaluate("0 °C to kelvin")?.formattedValue, "273.15 K")

        let kmToMi = try XCTUnwrap(calc.evaluate("120 km in mi"))
        XCTAssertEqual(kmToMi.kind, .unitConversion)
        XCTAssertEqual(Double(kmToMi.copyValue) ?? 0, 74.5645, accuracy: 0.01)
        XCTAssertTrue(kmToMi.formattedValue.hasSuffix("mi"))

        // "in" as both inch unit and conversion preposition
        XCTAssertEqual(calc.evaluate("10 in in cm")?.formattedValue, "25.4 cm")
        XCTAssertEqual(calc.evaluate("25.4 cm in in")?.formattedValue, "10 in")
        XCTAssertEqual(calc.evaluate("12,5 cm to mm")?.formattedValue, "125 mm")
    }

    func testUnitConversionsMassAreaVolumeSpeedDuration() {
        let calc = makeCalculator()

        XCTAssertEqual(calc.evaluate("1000 g in kg")?.formattedValue, "1 kg")
        XCTAssertEqual(calc.evaluate("1 km2 in ha")?.formattedValue, "100 ha")
        XCTAssertEqual(calc.evaluate("1000 ml in l")?.formattedValue, "1 L")
        XCTAssertEqual(calc.evaluate("10 fl oz in ml")?.formattedValue, "295.735 ml")
        XCTAssertEqual(calc.evaluate("10 m/s in km/h")?.formattedValue, "36 km/h")
        XCTAssertEqual(calc.evaluate("1 day in hours")?.formattedValue, "24 h")
        XCTAssertEqual(calc.evaluate("1 wk in days")?.formattedValue, "7 d")
        XCTAssertEqual(calc.evaluate("1.5 h in min")?.formattedValue, "90 min")
    }

    func testUnitConversionsStorageSIVsBinaryExactFactors() {
        let calc = makeCalculator()

        // Binary (IEC 1024)
        XCTAssertEqual(calc.evaluate("1 KiB in B")?.formattedValue, "1024 B")
        XCTAssertEqual(calc.evaluate("1 MiB in KiB")?.formattedValue, "1024 KiB")
        XCTAssertEqual(calc.evaluate("1 GiB in MiB")?.formattedValue, "1024 MiB")
        XCTAssertEqual(calc.evaluate("1 TiB in GiB")?.formattedValue, "1024 GiB")
        XCTAssertEqual(calc.evaluate("1 GiB in B")?.copyValue, "1073741824")

        // SI (1000)
        XCTAssertEqual(calc.evaluate("1 KB in B")?.formattedValue, "1000 B")
        XCTAssertEqual(calc.evaluate("1 MB in KB")?.formattedValue, "1000 KB")
        XCTAssertEqual(calc.evaluate("1 GB in MB")?.formattedValue, "1000 MB")
        XCTAssertEqual(calc.evaluate("1 TB in GB")?.formattedValue, "1000 GB")
        XCTAssertEqual(calc.evaluate("1 GB in B")?.copyValue, "1000000000")
    }

    func testUnitConversionsCSS() {
        let calc = makeCalculator()

        let pxToRem = calc.evaluate("24 px in rem")
        XCTAssertEqual(pxToRem?.kind, .unitConversion)
        XCTAssertEqual(pxToRem?.formattedValue, "1.5 rem")
        XCTAssertEqual(pxToRem?.copyValue, "1.5")

        XCTAssertEqual(calc.evaluate("1.5 rem in px")?.formattedValue, "24 px")
        XCTAssertEqual(calc.evaluate("12 pt in px")?.formattedValue, "16 px")
        XCTAssertEqual(calc.evaluate("16 px in pt")?.formattedValue, "12 pt")
        XCTAssertEqual(calc.evaluate("24px in rem")?.formattedValue, "1.5 rem")
        XCTAssertEqual(calc.evaluate("(16 + 8) px in rem")?.formattedValue, "1.5 rem")
    }

    // MARK: - Timezones

    func testTimezonesWithFixedDate() throws {
        // Fixed instant: 2026-12-15 12:00 UTC (winter: EST=-5, PST=-8, London=0, Helsinki=+2, Tokyo=+9)
        let calc = makeCalculator()

        let estToHelsinki = try XCTUnwrap(calc.evaluate("14:00 EST in Helsinki"))
        XCTAssertEqual(estToHelsinki.kind, .timezone)
        XCTAssertEqual(estToHelsinki.copyValue, "21:00")
        XCTAssertTrue(estToHelsinki.formattedValue.hasPrefix("21:00"))

        let timeInTokyo = try XCTUnwrap(calc.evaluate("time in Tokyo"))
        XCTAssertEqual(timeInTokyo.kind, .timezone)
        XCTAssertEqual(timeInTokyo.copyValue, "21:00")

        let nowInLondon = try XCTUnwrap(calc.evaluate("now in London"))
        XCTAssertEqual(nowInLondon.copyValue, "12:00")

        let pstToLondon = try XCTUnwrap(calc.evaluate("2:30pm PST in London"))
        XCTAssertEqual(pstToLondon.kind, .timezone)
        XCTAssertEqual(pstToLondon.copyValue, "22:30")

        let spacedPm = try XCTUnwrap(calc.evaluate("2:30 pm san francisco to london"))
        XCTAssertEqual(spacedPm.copyValue, "22:30")

        // Local timezone (Helsinki UTC+2) -> London (UTC+0)
        let localToLondon = try XCTUnwrap(calc.evaluate("14:00 in London"))
        XCTAssertEqual(localToLondon.copyValue, "12:00")

        // 12am / 12pm midnight & noon handling
        XCTAssertEqual(calc.evaluate("12am UTC in Helsinki")?.copyValue, "02:00")
        XCTAssertEqual(calc.evaluate("12pm UTC in Helsinki")?.copyValue, "14:00")
        XCTAssertEqual(calc.evaluate("2pm EST in Helsinki")?.copyValue, "21:00")

        // Crosses midnight into next day
        let nextDay = try XCTUnwrap(calc.evaluate("20:00 EST in Helsinki"))
        XCTAssertEqual(nextDay.copyValue, "03:00")
        XCTAssertTrue(nextDay.formattedValue.contains("+1d"))

        // Fallback to TimeZone.knownTimeZoneIdentifiers city segment (Atlantic/Reykjavik = UTC+0)
        let fallbackCity = try XCTUnwrap(calc.evaluate("14:00 Helsinki in Reykjavik"))
        XCTAssertEqual(fallbackCity.copyValue, "12:00")
    }

    func testTimezonesFixedAbbreviationsVsSeasonalCities() throws {
        // Winter instant: 2026-12-15 12:00 UTC (Helsinki = UTC+2, New York = UTC-5, London = UTC+0)
        let winterCalc = makeCalculator()
        let helsinkiWinterAbbr = try XCTUnwrap(Self.helsinki.abbreviation(for: Self.fixedDate))

        let edtInHelsinkiWinter = try XCTUnwrap(winterCalc.evaluate("14:00 EDT in Helsinki"))
        XCTAssertEqual(edtInHelsinkiWinter.copyValue, "20:00")
        XCTAssertEqual(edtInHelsinkiWinter.formattedValue, "20:00 \(helsinkiWinterAbbr)")

        let estInEdt = try XCTUnwrap(winterCalc.evaluate("14:00 EST in EDT"))
        XCTAssertEqual(estInEdt.formattedValue, "15:00 EDT")
        XCTAssertEqual(estInEdt.copyValue, "15:00")

        let edtInEet = try XCTUnwrap(winterCalc.evaluate("14:00 EDT in EET"))
        XCTAssertEqual(edtInEet.formattedValue, "20:00 EET")
        XCTAssertEqual(edtInEet.copyValue, "20:00")

        let bstInHelsinkiWinter = try XCTUnwrap(winterCalc.evaluate("14:00 BST in Helsinki"))
        XCTAssertEqual(bstInHelsinkiWinter.copyValue, "15:00")
        XCTAssertEqual(bstInHelsinkiWinter.formattedValue, "15:00 \(helsinkiWinterAbbr)")

        let bstInEet = try XCTUnwrap(winterCalc.evaluate("14:00 BST in EET"))
        XCTAssertEqual(bstInEet.formattedValue, "15:00 EET")
        XCTAssertEqual(bstInEet.copyValue, "15:00")

        // Summer instant: 2026-07-15 12:00 UTC (Helsinki = UTC+3, New York = UTC-4, London = UTC+1)
        let utcCal = LauncherCalculator.gregorianCalendar(in: .gmt)
        let summerDate = utcCal.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12, minute: 0, second: 0))!
        let summerCalc = makeCalculator(now: summerDate)
        let helsinkiSummerAbbr = try XCTUnwrap(Self.helsinki.abbreviation(for: summerDate))
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let londonSummerAbbr = try XCTUnwrap(london.abbreviation(for: summerDate))

        let nycToHelsinkiSummer = try XCTUnwrap(summerCalc.evaluate("14:00 New York in Helsinki"))
        XCTAssertEqual(nycToHelsinkiSummer.copyValue, "21:00")
        XCTAssertEqual(nycToHelsinkiSummer.formattedValue, "21:00 \(helsinkiSummerAbbr)")

        let estInHelsinkiSummer = try XCTUnwrap(summerCalc.evaluate("14:00 EST in Helsinki"))
        XCTAssertEqual(estInHelsinkiSummer.copyValue, "22:00")
        XCTAssertEqual(estInHelsinkiSummer.formattedValue, "22:00 \(helsinkiSummerAbbr)")

        let timeInLondonSummer = try XCTUnwrap(summerCalc.evaluate("time in London"))
        XCTAssertEqual(timeInLondonSummer.copyValue, "13:00")
        XCTAssertEqual(timeInLondonSummer.formattedValue, "13:00 \(londonSummerAbbr)")
    }

    func testTimezoneShorthandsLocalHereAndDSTSpringForwardGap() throws {
        let winterCalc = makeCalculator()
        XCTAssertEqual(winterCalc.evaluate("9:00 pt in et")?.copyValue, "12:00")
        XCTAssertEqual(winterCalc.evaluate("14:00 ct in mt")?.copyValue, "13:00")
        XCTAssertEqual(winterCalc.evaluate("time in pt")?.copyValue, "04:00")
        XCTAssertEqual(winterCalc.evaluate("12:00 UTC in local")?.copyValue, "14:00")
        XCTAssertEqual(winterCalc.evaluate("12:00 UTC to here")?.copyValue, "14:00")
        XCTAssertEqual(winterCalc.evaluate("14:00 local in UTC")?.copyValue, "12:00")
        XCTAssertEqual(winterCalc.evaluate("14:00 here in London")?.copyValue, "12:00")
        XCTAssertEqual(winterCalc.evaluate("now in here")?.copyValue, "14:00")

        let utcCal = LauncherCalculator.gregorianCalendar(in: .gmt)
        let summerDate = try XCTUnwrap(utcCal.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12, minute: 0, second: 0)))
        let summerCalc = makeCalculator(now: summerDate)
        XCTAssertEqual(summerCalc.evaluate("time in pt")?.copyValue, "05:00")
        XCTAssertEqual(summerCalc.evaluate("time in et")?.copyValue, "08:00")

        // US DST spring-forward Sunday (2026-03-08): 02:30 does not exist in America/New_York or America/Los_Angeles.
        let springForwardDate = try XCTUnwrap(utcCal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 15, minute: 0, second: 0)))
        let springCalc = makeCalculator(now: springForwardDate)
        XCTAssertEqual(springCalc.evaluate("02:30 et in utc")?.copyValue, "07:30")
        XCTAssertEqual(springCalc.evaluate("2:30am pt in utc")?.copyValue, "10:30")
    }

    // MARK: - Date Math

    func testDateMathWithFixedDate() {
        // Fixed date in Europe/Helsinki: 2026-12-15 (Tuesday, ISO week 51)
        let calc = makeCalculator()

        let plusDays = calc.evaluate("today + 14 days")
        XCTAssertEqual(plusDays?.kind, .dateMath)
        XCTAssertEqual(plusDays?.copyValue, "2026-12-29")
        XCTAssertEqual(plusDays?.formattedValue, "Tue, Dec 29, 2026")

        let minusWeeks = calc.evaluate("today - 3 weeks")
        XCTAssertEqual(minusWeeks?.kind, .dateMath)
        XCTAssertEqual(minusWeeks?.copyValue, "2026-11-24")

        let plusMonths = calc.evaluate("today + 2 months")
        XCTAssertEqual(plusMonths?.copyValue, "2027-02-15")

        let plusYear = calc.evaluate("today + 1 year")
        XCTAssertEqual(plusYear?.copyValue, "2027-12-15")

        let daysUntil = calc.evaluate("days until 2026-12-31")
        XCTAssertEqual(daysUntil?.kind, .dateMath)
        XCTAssertEqual(daysUntil?.formattedValue, "16 days")
        XCTAssertEqual(daysUntil?.copyValue, "16")

        let daysSince = calc.evaluate("days since 2026-01-01")
        XCTAssertEqual(daysSince?.kind, .dateMath)
        XCTAssertEqual(daysSince?.formattedValue, "348 days")
        XCTAssertEqual(daysSince?.copyValue, "348")

        let oneDay = calc.evaluate("days until 2026-12-16")
        XCTAssertEqual(oneDay?.formattedValue, "1 day")
        XCTAssertEqual(oneDay?.copyValue, "1")

        // Finnish D.M.YYYY format
        let finnishUntil = calc.evaluate("days until 24.12.2026")
        XCTAssertEqual(finnishUntil?.kind, .dateMath)
        XCTAssertEqual(finnishUntil?.formattedValue, "9 days")
        XCTAssertEqual(finnishUntil?.copyValue, "9")

        let finnishSince = calc.evaluate("days since 1.12.2026")
        XCTAssertEqual(finnishSince?.formattedValue, "14 days")
        XCTAssertEqual(finnishSince?.copyValue, "14")

        let weekNumber = calc.evaluate("week number")
        XCTAssertEqual(weekNumber?.kind, .dateMath)
        XCTAssertEqual(weekNumber?.formattedValue, "Week 51")
        XCTAssertEqual(weekNumber?.copyValue, "51")
    }
}
