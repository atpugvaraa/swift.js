import XCTest

@testable import Core

final class TranspilerIntegrationTests: XCTestCase {
    func testTranspilerRendersBasicSwiftUIView() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    Text("Hello")
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains("export default function Page()"))
        XCTAssertTrue(output.hasPrefix("'use client';"), output)  // even without @State
        XCTAssertTrue(output.contains("<Text"))
        XCTAssertTrue(output.contains("<Text>\n{\"Hello\"}\n</Text>"))
    }

    func testTranspilerReportsUnsupportedCapabilitiesWithoutImportingThem() {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    TabView {
                        Text("Hello").shadow(radius: 4)
                        Image("photo")
                    }
                }
            }
            """

        XCTAssertThrowsError(try Transpiler().transpile(source, fileName: "Page.swift")) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("Page.swift:5:9: error: not yet supported: view TabView"), message)
            XCTAssertTrue(message.contains("Page.swift:6:26: error: not yet supported: modifier .shadow"), message)
            XCTAssertTrue(message.contains("Page.swift:7:13: error: not yet supported: Image form (only Image(systemName:))"), message)
            XCTAssertFalse(message.contains("argument"), "unsupported views report once:\n\(message)")
        }
    }

    func testConstructsThatWereOnceDroppedNowTranslate() throws {
        let source = """
            import SwiftUI

            struct Todo {
                var title: String
            }

            struct Page: View {
                @State private var count = 0

                var doubled: Int { count * 2 }

                var body: some View {
                    VStack {
                        if count > 0 {
                            Text("Positive")
                        }
                        Text("Count").onTapGesture { count += 1 }
                    }
                }

                func reset() { count = 0 }
            }
            """

        // Each of these used to be silently dropped; all of them translate now.
        let output = try Transpiler().transpile(source, fileName: "Page.swift")
        for expected in ["export type Todo", "const doubled = count * 2;", "{count > 0 && <Text>",
                         "onClick={() => setCount((count) => count + 1)}>", "const reset = () => {"] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testFontTextStyleMapsToSwiftUIJSToken() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    Text("Hi").font(.largeTitle)
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains(#"style={{ fontSize: "var(--sw-font-size-large-title)" }}"#), output)
        XCTAssertFalse(output.contains("data-font"), output)
        XCTAssertFalse(output.contains("Unsupported modifier: font"), output)
    }

    func testStacksDefaultToCenterAlignmentLikeSwiftUI() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    VStack {
                        HStack(alignment: .top) {
                            Text("A")
                        }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains(#"<VStack alignment={"center"}>"#), output)
        XCTAssertTrue(output.contains(#"<HStack alignment={"top"}>"#), output)
    }

    func testAlignmentsMapToSwiftUIJSNames() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    VStack(alignment: .trailing) {
                        ZStack(alignment: .bottom) { Text("A") }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains(#"<VStack alignment={"trailing"}>"#), output)
        XCTAssertTrue(output.contains(#"<ZStack alignment={"bottom"}>"#), output)

        let unsupported = source.replacingOccurrences(of: ".bottom", with: ".topLeading")
        XCTAssertThrowsError(try Transpiler().transpile(unsupported, fileName: "Page.swift")) { error in
            XCTAssertTrue("\(error)".contains("Page.swift:6:31: error: not yet supported: alignment .topLeading"), "\(error)")
        }
    }

    func testModifiersMapToCSSAndRejectUnsupportedForms() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    Text("Hi")
                        .bold()
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.blue)
                        .cornerRadius(8)
                        .opacity(0.5)
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "fontWeight: 700", #"color: "var(--sw-color-label-secondary)""#,
            #"background: "var(--sw-color-blue)""#, #"width: "100%""#, "minHeight: 44", #"justifyContent: "center""#,
            "borderRadius: 8", "opacity: 0.5",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let unsupported = """
            import SwiftUI

            struct Page: View {
                let tint = Color.red
                var body: some View {
                    VStack {
                        Text("Hi").padding(.horizontal).foregroundStyle(tint)
                        Text("Order").background(.red).padding()
                    }
                }
            }
            """
        XCTAssertThrowsError(try Transpiler().transpile(unsupported, fileName: "Page.swift")) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("Page.swift:7:23: error: not yet supported: .padding(.horizontal)"), message)
            XCTAssertTrue(message.contains("Page.swift:7:44: error: not yet supported: .foregroundStyle(tint)"), message)
            XCTAssertTrue(message.contains("Page.swift:8:43: error: not yet supported: .padding in this position"), message)
        }
    }

    func testBodyWithSeveralRootViewsIsReported() {
        let twoRootViews = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    Text("One")
                    Text("Two")
                }
            }
            """
        XCTAssertThrowsError(try Transpiler().transpile(twoRootViews)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: body with 2 statements"), "\(error)")
        }
    }

    func testStateBindingsBecomeValueAndSetter() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var draft = ""
                @State private var password = ""
                @State private var showDone = true

                var body: some View {
                    VStack {
                        TextField("New todo", text: $draft)
                        SecureField("Password", text: $password)
                        Toggle("Show completed", isOn: $showDone)
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"<TextField placeholder={"New todo"} value={draft} onChange={(e) => setDraft(e.target.value)} />"#,
            #"<SecureField placeholder={"Password"} value={password} onChange={(e) => setPassword(e.target.value)} />"#,
            "<Text>\n{\"Show completed\"}\n</Text>",
            #"<Toggle aria-label={"Show completed"} isOn={showDone} onChange={setShowDone} />"#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testBindingToNonStateIsReported() {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    TextField("Name", text: .constant("x"))
                }
            }
            """

        XCTAssertThrowsError(try Transpiler().transpile(source, fileName: "Page.swift")) { error in
            XCTAssertTrue("\(error)".contains("Page.swift:5:33: error: not yet supported: binding .constant(\"x\")"), "\(error)")
        }
    }

    func testComputedPropertiesBecomeConstsBeforeReturn() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var count = 2
                var doubled: Int { count * 2 }
                var label: String {
                    return "Doubled: \\(doubled)"
                }

                var body: some View {
                    Text(label)
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains("const doubled = count * 2;"), output)
        XCTAssertTrue(output.contains("const label = `Doubled: ${doubled}`;"), output)
        XCTAssertLessThan(output.range(of: "const label")!.lowerBound, output.range(of: "return (")!.lowerBound)
    }

    func testMethodsBecomeTypedFunctionsWithStateSetters() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var count = 0
                @State private var note = ""

                var body: some View {
                    Button("Add") { add(5, label: "five") }
                }

                func add(_ amount: Int, label: String) {
                    if amount > 0 {
                        count += amount
                    } else {
                        reset()
                    }
                    note = label
                }

                func reset() {
                    count = 0
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "const add = (amount: number, label: string) => {",
            "setCount((count) => count + amount);",
            "reset();",
            "setNote(label);",
            "const reset = () => {",
            "add(5, \"five\");",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testOptionalBindingsDeclareAndCheck() throws {
        let source = """
            import SwiftUI

            struct Item: Identifiable {
                let id = UUID()
                var done = false
            }

            struct Page: View {
                @State private var items: [Item] = []
                @State private var name: String? = nil

                var body: some View {
                    Button("Go") { toggle(items.first) }
                }

                func toggle(_ item: Item?) {
                    guard let item else { return }
                    if let index = items.firstIndex(where: { $0.id == item.id }) {
                        items[index].done.toggle()
                    }
                    if let current = name, current.count > 2 {
                        name = current + "!"
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "if (!(item != null)) {",
            "const index = items.findIndex(($0) => $0.id === item.id);",
            "if (index !== -1) {",
            "setItems((items) => items.map((_item, _index) => _index === index ? { ..._item, done: !_item.done } : _item));",
            "const current = name;",
            "if (current != null && current.length > 2) {",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testViewParametersBecomeTypedPropsWithCallSites() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var taps = 0

                var body: some View {
                    VStack {
                        Row(title: "Taps", count: taps) { taps += 1 }
                        Header()
                    }
                }
            }

            struct Row: View {
                let title: String
                var count: Int
                let onTap: () -> Void

                var body: some View {
                    Button("\\(title): \\(count)") { onTap() }
                }
            }

            struct Header: View {
                var body: some View { Text("Header") }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"<Row title={"Taps"} count={taps} onTap={() => setTaps((taps) => taps + 1)} />"#,
            "<Header />",
            "export const Row = ({ title, count, onTap }: { title: string; count: number; onTap: () => void }) => {",
            "onTap();",
            "import { Button, Text, VStack } from '@swiftuijs/ui';",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testOperatorsFoldWithSwiftPrecedence() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var a = 1
                var sum: Int { a + 2 * 3 }
                var grouped: Int { (a + 2) * 3 }
                var label: String { a == 1 ? "one" : "many" }

                var body: some View {
                    Text(a > 0 && a != 2 ? "yes" : "no")
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "const sum = a + 2 * 3;",
            "const grouped = (a + 2) * 3;",
            #"const label = a === 1 ? "one" : "many";"#,
            #"{(a > 0 && a !== 2) ? "yes" : "no"}"#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let range = source.replacingOccurrences(of: "var sum: Int { a + 2 * 3 }", with: "var r: ClosedRange<Int> { 0...a }")
        XCTAssertThrowsError(try Transpiler().transpile(range)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: operator ..."), "\(error)")
        }
    }

    func testIfInViewContentBecomesConditionalJSX() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var count = 0

                var body: some View {
                    VStack {
                        if count > 0 {
                            Text("Positive")
                        }
                        if count == 0 {
                            Text("Zero")
                        } else if count < 3 {
                            Text("Few")
                        } else {
                            Text("Many")
                            Text("Really")
                        }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "{count > 0 && <Text>",
            "{count === 0 ? <Text>",
            ": count < 3 ? <Text>",
            ": <>\n<Text>",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testForEachBecomesKeyedMap() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var names: [String] = ["Ada", "Grace"]
                @State private var showAll = true

                var body: some View {
                    VStack {
                        ForEach(names, id: \\.self) { name in
                            Text(name)
                        }
                        ForEach(0..<3) { i in
                            if showAll {
                                Text("Row \\(i)")
                            }
                        }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "useState<string[]>([\"Ada\", \"Grace\"])",
            "{names.map((name) => <Text key={name}>",
            "{Array.from({ \"length\": 3 }, (_, i) => i).map((i) => showAll && <Text key={i}>",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
        XCTAssertFalse(output.contains("ForEach"), output)

        let several = source.replacingOccurrences(of: "Text(name)", with: "Text(name)\n Text(name)")
        XCTAssertThrowsError(try Transpiler().transpile(several)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: ForEach item with several views"), "\(error)")
        }
    }

    func testClosuresEmitAsArrowFunctions() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var count = 0

                var body: some View {
                    VStack {
                        Button(action: {
                            count += 1
                            count *= 2
                        }) {
                            Text("Bump")
                        }
                        Row { count = 0 }
                    }
                }
            }

            struct Row: View {
                let onReset: () -> Void
                var body: some View { Button("Reset") { onReset() } }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "onClick={() => {",
            "setCount((count) => count + 1);",
            "setCount((count) => count * 2);",
            "<Text>\n{\"Bump\"}\n</Text>",
            "onReset={() => setCount(0)}",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testStateMutationsBecomeImmutableUpdates() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var isOn = false
                @State private var names: [String] = []
                @State private var flags: [Bool] = [false, true]
                @State private var count = 0

                var body: some View {
                    VStack {
                        Button("Go") { run() }
                        Button("Clear") { names.removeAll { $0.isEmpty } }
                    }
                }

                func run() {
                    isOn.toggle()
                    names.append("x")
                    names.insert("first", at: 0)
                    names.remove(at: 1)
                    flags[1].toggle()
                    count += 1
                    count += 1
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "setIsOn((isOn) => !isOn);",
            #"setNames((names) => names.concat(["x"]));"#,
            #"setNames((names) => names.slice(0, 0).concat(["first"], names.slice(0)));"#,
            "setNames((names) => names.filter((_item, _index) => _index !== 1));",
            "setFlags((flags) => flags.map((_item, _index) => _index === 1 ? !_item : _item));",
            "setCount((count) => count + 1);",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let stale = source.replacingOccurrences(of: "count += 1\n        count += 1", with: "count += 1\n        names.append(\"\\(count)\")")
        XCTAssertThrowsError(try Transpiler().transpile(stale)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: reading count after changing it in the same action in Page"), "\(error)")
        }
    }

    func testSwiftLibraryMembersMapToJavaScript() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var names: [String] = ["Ada", "Grace"]
                @State private var draft = ""
                @State private var id = UUID().uuidString

                var total: Int { names.count }
                var empty: Bool { names.isEmpty }
                var long: [String] { names.filter { $0.count > 3 } }
                var shout: String { names.map { $0.uppercased() }.joined(separator: ", ") }
                var hasAda: Bool { names.contains("Ada") }
                var hasShort: Bool { names.contains { $0.count < 4 } }
                var firstG: String? { names.first(where: { $0.hasPrefix("G") }) }
                var letters: Int { names.reduce(0) { $0 + $1.count } }
                var canAdd: Bool { !draft.trimmingCharacters(in: .whitespaces).isEmpty }
                var label: String { String(self.total) }

                var body: some View { Text(label) }
            }
            """

        let output = try Transpiler().transpile(source.replacingOccurrences(of: "UUID().uuidString", with: "\"\""))

        for expected in [
            "const total = names.length;",
            "const empty = names.length === 0;",
            "const long = names.filter(($0) => $0.length > 3);",
            #"const shout = names.map(($0) => $0.toUpperCase()).join(", ");"#,
            #"const hasAda = names.includes("Ada");"#,
            "const hasShort = names.some(($0) => $0.length < 4);",
            #"const firstG = names.find(($0) => $0.startsWith("G"));"#,
            "const letters = names.reduce(($0, $1) => $0 + $1.length, 0);",
            "const canAdd = !(draft.trim().length === 0);",
            "const label = String(total);",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let index = source.replacingOccurrences(of: "names.first(where:", with: "names.firstIndex(where:")
        XCTAssertThrowsError(try Transpiler().transpile(index)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: call to names.firstIndex()"), "\(error)")
        }
    }

    func testModelStructsBecomeTypesWithMemberwiseInitializers() throws {
        let source = """
            import SwiftUI

            struct Todo: Identifiable {
                let id = UUID()
                var title: String
                var done = false
                var note: String?
            }

            struct Page: View {
                @State private var todos: [Todo] = []

                var body: some View {
                    VStack {
                        ForEach(todos) { todo in
                            Row(todo: todo)
                        }
                        Button("Add") { todos.append(Todo(title: "New", note: nil)) }
                    }
                }
            }

            struct Row: View {
                let todo: Todo
                var body: some View { Text(todo.title) }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "export type Todo = { id: string; title: string; done: boolean; note: string | null };",
            "export const Todo = (init: { title: string; done?: boolean; note?: string | null }): Todo => ({ id: crypto.randomUUID(), done: false, note: null, ...init });",
            "useState<Todo[]>([])",
            #"setTodos((todos) => todos.concat([Todo({ "title": "New", "note": null })]));"#,
            "{todos.map((todo) => <Row key={todo.id} todo={todo} />)}",
            "({ todo }: { todo: Todo })",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testStringLiteralsInsideInterpolationKeepQuotes() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var done = false
                var body: some View {
                    Text("Status: \\(done ? "read" : "unread")")
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains(#"{`Status: ${done ? "read" : "unread"}`}"#), output)
    }

    func testBehaviorModifiers() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var done = false
                @State private var name = ""

                var body: some View {
                    VStack {
                        Text("Task").strikethrough(done).italic().onTapGesture { done.toggle() }
                        Button("Save") { done = true }.disabled(name.isEmpty)
                        Text("Plain").underline()
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"textDecoration: done ? "line-through" : "none""#,
            #"fontStyle: "italic""#,
            #"<div style={{ display: "contents" }} onClick={() => setDone((done) => !done)}>"#,
            "disabled={name.length === 0}",
            #"textDecoration: "underline""#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let container = source.replacingOccurrences(of: "Text(\"Plain\").underline()", with: "VStack { Text(\"x\") }.disabled(true)")
        XCTAssertThrowsError(try Transpiler().transpile(container)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: .disabled on VStack"), "\(error)")
        }
    }

    func testNavigationStackAndListRows() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var items: [String] = ["A"]

                var body: some View {
                    NavigationStack {
                        List {
                            Text("Header")
                            ForEach(items, id: \\.self) { item in
                                Text(item)
                            }
                            ForEach(items, id: \\.self) { item in
                                if item.isEmpty {
                                    Text(item)
                                }
                            }
                        }
                        .navigationTitle("Items")
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"<NavigationStack style={{ height: "100dvh" }}>"#,
            #"<StandardPage id={"root"} navigationTitle={"Items"}>"#,
            #"<List style={{ alignSelf: "stretch" }}>"#,
            #"{items.map((item) => (<div key={item} style={{ padding: "11px 16px""#,
            "import { List, NavigationStack, StandardPage, Text } from '@swiftuijs/ui';",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
        XCTAssertFalse(output.contains("<List navigationTitle"), output)
        XCTAssertFalse(output.contains("key={undefined}"), output)
        XCTAssertTrue(output.contains(#"{items.map((item) => item.length === 0 ? <div key={item} style={{"#), output)
    }

    func testSFSymbolsBecomeLucideIcons() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var done = false
                var body: some View {
                    HStack {
                        Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        Image(systemName: "trash").foregroundStyle(.red)
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "import { CircleCheckIcon, CircleIcon, Trash2Icon } from 'lucide-react';",
            #"{done ? <CircleCheckIcon size={"1em"} aria-hidden={true} /> : <CircleIcon size={"1em"} aria-hidden={true} />}"#,
            #"<Trash2Icon size={"1em"} aria-hidden={true} style={{ color: "var(--sw-color-red)" }} />"#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let unknown = source.replacingOccurrences(of: "\"trash\"", with: "\"atom\"")
        XCTAssertThrowsError(try Transpiler().transpile(unknown)) { error in
            XCTAssertTrue("\(error)".contains(#"not yet supported: SF Symbol "atom" (no icon mapping yet)"#), "\(error)")
        }
    }

    func testProjectFilesImportEachOther() throws {
        let page = """
            import SwiftUI

            struct Page: View {
                @State private var todos: [Todo] = []
                var body: some View {
                    VStack {
                        ForEach(todos) { todo in
                            TodoRow(todo: todo)
                        }
                        Button("Add") { todos.append(Todo(title: "x")) }
                    }
                }
            }
            """
        let row = """
            import SwiftUI

            struct TodoRow: View {
                let todo: Todo
                var body: some View { Text(todo.title) }
            }
            """
        let model = """
            import Foundation

            struct Todo: Identifiable {
                let id = UUID()
                var title: String
            }
            """

        let results = Transpiler().transpile(project: [
            TranspileInput(fileName: "Page.swift", source: page, module: "@/app/page"),
            TranspileInput(fileName: "TodoRow.swift", source: row, module: "@/views/TodoRow"),
            TranspileInput(fileName: "Todo.swift", source: model, module: "@/views/Todo"),
        ])
        let outputs = try results.map { try $0.get() }

        XCTAssertTrue(outputs[0].contains("import { Todo } from '@/views/Todo';"), outputs[0])
        XCTAssertTrue(outputs[0].contains("import { TodoRow } from '@/views/TodoRow';"), outputs[0])
        XCTAssertTrue(outputs[0].contains("useState<Todo[]>([])"), outputs[0])
        XCTAssertTrue(outputs[1].contains("import { Todo } from '@/views/Todo';"), outputs[1])
        XCTAssertTrue(outputs[1].contains("export const TodoRow = ({ todo }: { todo: Todo }) => {"), outputs[1])
        XCTAssertTrue(outputs[2].contains("export type Todo = { id: string; title: string };"), outputs[2])
        XCTAssertFalse(outputs[2].contains("import {"), outputs[2])  // Foundation needs no import
    }

    func testIntegerDivisionTruncatesLikeSwift() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var count = 7
                @State private var price: Double = 7
                @State private var items: [String] = []

                var half: Int { count / 2 }
                var halfPrice: Double { price / 2 }
                var literal: Int { 7 / 2 }
                var ratio: Double { 7.0 / 2 }
                var perItem: Int { 10 / items.count }

                var body: some View {
                    Button("Halve") { count /= 2 }
                }

                func split(_ total: Int) -> Int { return total / 3 }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "const half = Math.trunc(count / 2);",
            "const halfPrice = price / 2;",
            "const literal = Math.trunc(7 / 2);",
            "const ratio = 7 / 2;",
            "const perItem = Math.trunc(10 / items.length);",
            "setCount((count) => Math.trunc(count / 2))",
            "return Math.trunc(total / 3);",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let unknown = source.replacingOccurrences(of: "func split(_ total: Int) -> Int { return total / 3 }",
                                                  with: "func split(_ values: [Double]) -> Double { return values[0] / values[1] }")
        XCTAssertThrowsError(try Transpiler().transpile(unknown)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: division with operands of unknown numeric type"), "\(error)")
        }
    }

    func testSingleExpressionMethodsReturnImplicitly() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var count = 1
                var body: some View { Text("\\(doubled(count))") }
                func doubled(_ n: Int) -> Int { n * 2 }
                func log() { print(count) }
            }
            """

        let output = try Transpiler().transpile(source.replacingOccurrences(of: "func log() { print(count) }", with: ""))

        XCTAssertTrue(output.contains("return n * 2;"), output)
    }

    func testViewLetConstantsBecomeConsts() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                let title = "Todos"
                let step: Int = 5
                @State private var count = 0

                var body: some View {
                    Button("\\(title) +\\(step)") { count += step }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        XCTAssertTrue(output.contains(#"const title = "Todos";"#), output)
        XCTAssertTrue(output.contains("const step = 5;"), output)
        XCTAssertTrue(output.contains("setCount((count) => count + step)"), output)
    }

    func testEnumsBecomeStringUnions() throws {
        let source = """
            import SwiftUI

            enum Theme: String, CaseIterable, Identifiable {
                case light, dark
                case system
                var id: String { rawValue }
            }

            struct Settings {
                var theme: Theme = .system
            }

            struct Page: View {
                @State private var settings = Settings()
                @State private var theme: Theme = .light

                var isDark: Bool { theme == .dark || settings.theme == Theme.dark }

                var body: some View {
                    VStack {
                        ForEach(Theme.allCases) { option in
                            Button(option.rawValue) { theme = option }
                        }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"export type Theme = "light" | "dark" | "system";"#,
            #"export const Theme = { allCases: ["light", "dark", "system"] as Theme[] };"#,
            #"export type Settings = { theme: Theme };"#,
            #"theme: "system""#,
            #"useState<Theme>("light")"#,
            #"const isDark = theme === "dark" || settings.theme === "dark";"#,
            "{Theme.allCases.map((option) => <Button key={option}",
            "{option}",
            "setTheme(option)",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let associated = source.replacingOccurrences(of: "case system", with: "case custom(String)")
        XCTAssertThrowsError(try Transpiler().transpile(associated)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: enum case custom(String)"), "\(error)")
        }
    }

    func testSwitchBecomesConditionalChain() throws {
        let source = """
            import SwiftUI

            enum Mode { case idle, loading, done, failed }

            struct Page: View {
                @State private var mode: Mode = .idle
                @State private var label = ""

                var body: some View {
                    switch mode {
                    case .idle:
                        Button("Start") { advance() }
                    case .loading, .failed:
                        Text("Working")
                    default:
                        Text(label)
                    }
                }

                func advance() {
                    switch mode {
                    case .idle: mode = .loading
                    case .loading: mode = .done
                    default: label = "finished"
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"<>{mode === "idle" ? <Button"#,
            #": (mode === "loading" || mode === "failed") ? <Text>"#,
            #"if (mode === "idle") {"#,
            #"setMode("loading");"#,
            #"} else if (mode === "loading") {"#,
            #"setLabel("finished");"#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let range = source.replacingOccurrences(of: "case .idle: mode = .loading", with: "case .idle where label.isEmpty: mode = .loading")
        XCTAssertThrowsError(try Transpiler().transpile(range)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: switch pattern .idle where label.isEmpty"), "\(error)")
        }
    }

    func testBindingPropsAndNestedBindings() throws {
        let source = """
            import SwiftUI

            struct Profile {
                var name = ""
                var size = 14
                var bold = false
            }

            struct Page: View {
                @State private var profile = Profile()
                @State private var total = 0

                var body: some View {
                    VStack {
                        TextField("Name", text: $profile.name)
                        Toggle("Bold", isOn: $profile.bold)
                        Counter(count: $profile.size)
                        Counter(count: $total)
                    }
                }
            }

            struct Counter: View {
                @Binding var count: Int

                var body: some View {
                    Button("+") { count += 1 }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "onChange={(e) => setProfile((profile) => ({ ...profile, name: e.target.value }))}",
            "onChange={(value) => setProfile((profile) => ({ ...profile, bold: value }))}",
            #"<Counter count={profile.size} setCount={(next) => setProfile((profile) => ({ ...profile, size: typeof next === "function" ? next(profile.size) : next }))} />"#,
            "<Counter count={total} setCount={setTotal} />",
            "export const Counter = ({ count, setCount }: { count: number; setCount: (value: number | ((current: number) => number)) => void }) => {",
            "setCount((count) => count + 1);",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testFormSectionDividerAndLabel() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                var body: some View {
                    Form {
                        Section("Account") {
                            Label("Signed in", systemImage: "person")
                        }
                        Divider()
                        Section(header: Text("About").bold()) {
                            Text("v1")
                        }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "<Form>",
            "<Section header={<Text>\n{\"Account\"}\n</Text>}>",
            #"<Label title={"Signed in"} icon={<UserIcon size={"1em"} aria-hidden={true} />} />"#,
            "<Divider />",
            "<Section header={<Text style={{ fontWeight: 700 }}>",
            "import { Divider, Form, Label, Section, Text } from '@swiftuijs/ui';",
            "import { UserIcon } from 'lucide-react';",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testSliderAndStepper() throws {
        let source = """
            import SwiftUI

            struct Settings { var size = 12 }

            struct Page: View {
                @State private var volume = 0.5
                @State private var settings = Settings()

                var body: some View {
                    VStack {
                        Slider(value: $volume)
                        Slider(value: $volume, in: 0...10, step: 2)
                        Stepper("Size", value: $settings.size, in: 8...24)
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "<Slider value={volume} onValueChange={setVolume} min={0} max={1} step={0.01} />",
            "<Slider value={volume} onValueChange={setVolume} min={0} max={10} step={2} />",
            #"<Stepper aria-label={"Size"} value={settings.size} onValueChange={(value) => setSettings((settings) => ({ ...settings, size: value }))} min={8} max={24} />"#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }

        let open = source.replacingOccurrences(of: "in: 8...24", with: "in: 8..<24")
        XCTAssertThrowsError(try Transpiler().transpile(open)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: Stepper range 8..<24"), "\(error)")
        }
    }

    func testPickerBuildsOptions() throws {
        let source = """
            import SwiftUI

            enum Theme: String, CaseIterable, Identifiable {
                case light, dark
                var id: String { rawValue }
            }

            struct Page: View {
                @State private var theme: Theme = .light
                @State private var size = 2

                var body: some View {
                    VStack {
                        Picker("Theme", selection: $theme) {
                            ForEach(Theme.allCases) { option in
                                Text(option.rawValue)
                            }
                        }
                        Picker("Size", selection: $size) {
                            Text("Small").tag(1)
                            Text("Medium").tag(2)
                        }
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"<Picker aria-label={"Theme"} selection={theme} onSelectionChange={(value) => setTheme(value as typeof theme)} options={Theme.allCases.map((option) => ({ "value": option, "label": option }))} />"#,
            #"options={[{ "value": 1, "label": "Small" }, { "value": 2, "label": "Medium" }]}"#,
            "setSize(value as typeof size)",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testNavigationLinkPushesPages() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var name = "Ada"

                var body: some View {
                    NavigationStack {
                        VStack {
                            NavigationLink("Profile") {
                                ProfileView(name: name)
                            }
                            NavigationLink("Inline") {
                                Text("Inline page").navigationTitle("Inline")
                            }
                            NavigationLink(destination: Text("Plain")) {
                                Label("Plain", systemImage: "star")
                            }
                        }
                        .navigationTitle("Home")
                    }
                }
            }

            struct ProfileView: View {
                let name: String
                var body: some View {
                    Text(name).navigationTitle(name)
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"<StandardPage id={"root"} navigationTitle={"Home"}>"#,
            "<NavigationLink destination={() => (<ProfileView name={name} />)}>",
            #"<NavigationLink destination={() => (<StandardPage id={"page-2"} navigationTitle={"Inline"}>"#,
            #"<StandardPage id={"page-3"}>"#,
            #"<StandardPage id={"ProfileView"} navigationTitle={name}>"#,
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testSheetAndAlertArePresentedFromBindings() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var showSheet = false
                @State private var showAlert = false
                @State private var count = 3

                var body: some View {
                    VStack {
                        Button("Edit") { showSheet = true }
                        Button("Reset", role: .destructive) { showAlert = true }
                    }
                    .sheet(isPresented: $showSheet) {
                        Text("Editing")
                    }
                    .alert("Reset count?", isPresented: $showAlert) {
                        Button("Reset", role: .destructive) { count = 0 }
                        Button("Cancel", role: .cancel) { }
                    } message: {
                        Text("This can't be undone.")
                    }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            #"buttonRole={"destructive"}"#,
            "<Sheet isPresented={showSheet} onDismiss={() => setShowSheet(false)}>",
            #"<Alert title={"Reset count?"} isVisible={showAlert} onDismiss={() => setShowAlert(false)}"#,
            #""label": "Reset", "style": "destructive", "action": () => {"#,
            "setCount(0);",
            #""label": "Cancel", "style": "cancel", "action": () => setShowAlert(false) }"#,
            #"message={"This can't be undone."}"#,
            "<>\n<VStack",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
    }

    func testOnAppearRunsInAMountEffect() throws {
        let source = """
            import SwiftUI

            struct Page: View {
                @State private var loaded = false
                @State private var log = ""

                var body: some View {
                    Text(loaded ? "Loaded" : "Loading")
                        .padding()
                        .onAppear { loaded = true }
                        .onDisappear { log = "gone" }
                }
            }
            """

        let output = try Transpiler().transpile(source)

        for expected in [
            "import { useEffect, useState } from 'react';",
            "useEffect(() => {\n    setLoaded(true);\n    return () => {\n      setLog(\"gone\");\n    };\n  }, []);",
        ] {
            XCTAssertTrue(output.contains(expected), "missing \(expected) in:\n\(output)")
        }
        XCTAssertFalse(output.contains("onAppear="), output)

        let nested = source.replacingOccurrences(of: "Text(loaded ? \"Loaded\" : \"Loading\")",
                                                 with: "VStack { Text(\"x\").onAppear { loaded = true } }")
        XCTAssertThrowsError(try Transpiler().transpile(nested)) { error in
            XCTAssertTrue("\(error)".contains("not yet supported: .onAppear below the root view of Page"), "\(error)")
        }
    }
}
