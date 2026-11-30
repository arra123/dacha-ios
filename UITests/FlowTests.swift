import XCTest

final class FlowTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
        app.launchArguments = ["-uitest", "-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func wait(_ e: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(e.waitForExistence(timeout: 12), "нет на экране: \(what)", file: file, line: line)
    }

    func testCaptureCanAlwaysBeClosed() {
        let start = app.buttons["Снять комнату"]
        wait(start, "Снять комнату")
        shot("01-главный")
        start.tap()
        let close = app.buttons["Закрыть съёмку"]
        wait(close, "крестик")
        XCTAssertTrue(close.isHittable, "крестик закрыт другим элементом")
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        XCTAssertTrue(app.buttons["Готово"].isHittable)
        shot("02-съёмка")
        app.buttons["Отметить"].firstMatch.tap()
        wait(app.buttons["Розетка"], "меню отметок")
        shot("03-отметить")
        app.buttons["Розетка"].tap()
        close.tap()
        wait(app.alerts.buttons["Продолжить"], "вопрос перед выходом")
        shot("04-выход")
        app.alerts.buttons["Продолжить"].tap()
        wait(close, "вернулись в съёмку")
        close.tap()
        wait(app.alerts.buttons["Удалить съёмку"], "удалить")
        app.alerts.buttons["Удалить съёмку"].tap()
        wait(start, "главный экран после выхода")
        XCTAssertTrue(start.isHittable)
    }

    func testPlotCapture() {
        let start = app.buttons["Снять участок"]
        wait(start, "Снять участок")
        XCTAssertTrue(start.isHittable)
        XCTAssertTrue(app.buttons["Снять комнату"].isHittable)
        start.tap()
        wait(app.staticTexts["42 м"], "сколько пройдено")
        wait(app.descendants(matching: .any)["Фото 850 из 1000"].firstMatch, "счётчик фото")
        wait(app.descendants(matching: .any)["photo-limit"].firstMatch, "предупреждение о лимите")
        XCTAssertTrue(app.buttons["Готово"].isHittable)
        app.buttons["Включить фонарик"].tap()
        shot("10-участок")
        app.buttons["Закрыть съёмку"].tap()
        wait(app.alerts.buttons["Удалить съёмку"], "вопрос перед выходом")
        app.alerts.buttons["Удалить съёмку"].tap()
        wait(start, "главный экран")
    }

    func testDoneOpensRoom() {
        app.buttons["Снять комнату"].tap()
        wait(app.buttons["Готово"], "Готово")
        app.buttons["Готово"].tap()
        wait(app.navigationBars["Кухня"], "комната после съёмки")
    }

    func testRoomMeasurements() {
        let card = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Кухня'")).firstMatch
        wait(card, "карточка комнаты")
        XCTAssertTrue(card.label.contains("Сохранено на сервере"), card.label)
        card.tap()
        wait(app.buttons["Розетка 1"], "список предметов")
        shot("05-комната")
        app.buttons["Розетка 1"].tap()
        wait(app.staticTexts["От пола"], "размеры розетки")
        XCTAssertTrue(app.staticTexts["95 см"].exists)
        shot("06-розетка")
        app.buttons["Расстояние до другого предмета"].tap()
        wait(app.buttons["Выбери второй предмет"], "выбор второго")
        app.buttons["Стол 1"].tap()
        wait(app.staticTexts["По горизонтали"], "расстояние между предметами")
        XCTAssertTrue(app.staticTexts["25 см"].exists)
        shot("07-между")
        app.buttons["Войти"].tap()
        wait(app.buttons["Снаружи"], "вид изнутри")
        sleep(1)
        shot("08-внутри")
        app.buttons["Снаружи"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        wait(app.buttons["Снять комнату"], "назад на главный")
    }

    func testSettingsAndHouse() {
        app.buttons["Настройки"].tap()
        wait(app.buttons["Редактор и отправка файлов"], "настройки")
        shot("09-настройки")
        app.buttons["Закрыть"].tap()
        wait(app.buttons["tasks"], "задания")
        XCTAssertEqual(app.buttons["tasks"].label, "Задания, новых: 2")
        XCTAssertTrue(app.buttons["tasks"].isHittable)
        app.buttons["tasks"].tap()
        wait(app.navigationBars["Задания"], "экран заданий")
        app.navigationBars.buttons.firstMatch.tap()
        wait(app.buttons["house"], "дом")
        app.buttons["house"].tap()
        let retry = app.buttons["Повторить"]
        if !retry.waitForExistence(timeout: 15) { shot("10-сбой") }
        wait(retry, "понятная ошибка без связи")
        shot("10-дом-без-связи")
        XCTAssertFalse(app.navigationBars["Дом"].exists, "план во весь экран, без шапки")
        XCTAssertTrue(app.buttons["Назад"].isHittable, "без связи можно выйти")
        app.buttons["Назад"].tap()
        wait(app.buttons["Снять комнату"], "назад на главный")
    }

    /// Самый крупный шрифт: кнопки и цифры должны оставаться доступными.
    func testLargestText() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let start = app.buttons["Снять комнату"]
        wait(start, "Снять комнату")
        XCTAssertTrue(start.isHittable)
        shot("11-крупный-главный")
        start.tap()
        wait(app.buttons["Закрыть съёмку"], "крестик")
        XCTAssertTrue(app.buttons["Закрыть съёмку"].isHittable)
        XCTAssertTrue(app.buttons["Готово"].isHittable)
        shot("12-крупный-съёмка")
        app.buttons["Готово"].tap()
        wait(app.buttons["Войти"], "комната")
        app.buttons["Розетка 1"].tap()
        wait(app.staticTexts["От пола"], "размеры розетки")
        XCTAssertTrue(app.buttons["Расстояние до другого предмета"].isHittable)
        XCTAssertTrue(app.buttons["Войти"].isHittable)
        shot("13-крупный-размеры")
    }

    func testUndoMark() {
        app.buttons["Снять комнату"].tap()
        wait(app.buttons["Готово"], "съёмка")
        app.buttons["Отметить"].firstMatch.tap()
        XCTAssertFalse(app.buttons["Убрать последнюю"].exists)
        app.buttons["Розетка"].tap()
        wait(app.staticTexts["Отмечено 1"], "счётчик")
        app.buttons["Отметить"].firstMatch.tap()
        wait(app.buttons["Убрать последнюю"], "отмена")
        app.buttons["Убрать последнюю"].tap()
        XCTAssertFalse(app.staticTexts["Отмечено 1"].waitForExistence(timeout: 2))
    }

    /// Находку с ПК можно подтвердить или убрать одним нажатием.
    func testConfirmFoundItem() {
        for right in [true, false] {
            app.terminate()
            app.launch()
            let card = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Кухня'")).firstMatch
            wait(card, "карточка комнаты")
            card.tap()
            let found = app.buttons["Кран? 1"]
            wait(found, "находка в списке")
            found.tap()
            wait(app.buttons["Верно"], "Верно")
            XCTAssertTrue(app.buttons["Верно"].isHittable)
            XCTAssertTrue(app.buttons["Неверно"].isHittable)
            XCTAssertTrue(app.buttons["Войти"].isHittable)
            if right { shot("14-находка") }
            app.buttons[right ? "Верно" : "Неверно"].tap()
            XCTAssertTrue(app.buttons["Верно"].waitForNonExistence(timeout: 5))
            XCTAssertFalse(found.exists)
            XCTAssertEqual(app.buttons["Кран 1"].waitForExistence(timeout: 3), right)
        }
    }
}
