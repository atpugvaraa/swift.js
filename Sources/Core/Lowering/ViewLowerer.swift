import Foundation
import SwiftSyntax

/// Converts SwiftUI view syntax to semantic IR view nodes
public class ViewLowerer {
    private let context: LoweringContext
    private let exprLowerer: ExpressionLowerer
    private let modifierLowerer: ModifierLowerer
    
    private var stmtLowerer: StatementLowerer?
    
    public init(context: LoweringContext, exprLowerer: ExpressionLowerer, modifierLowerer: ModifierLowerer) {
        self.context = context
        self.exprLowerer = exprLowerer
        self.modifierLowerer = modifierLowerer
    }
    
    public func setStatementLowerer(_ stmtLowerer: StatementLowerer) {
        self.stmtLowerer = stmtLowerer
    }
    
    public func lowerViewCall(_ callExpr: FunctionCallExprSyntax) -> IRViewNode? {
        guard let componentName = extractComponentName(callExpr.calledExpression) else {
            return nil
        }
        
        // Ensure it's a registered component (either runtime or custom)
        guard context.componentRegistry.isComponent(componentName) else {
            return nil
        }
        if componentName == "ForEach" {
            return lowerForEach(callExpr)
        }
        if componentName == "Image" {
            return lowerImage(callExpr)
        }
        if componentName == "Label" {
            return lowerLabel(callExpr)
        }
        if componentName == "Picker" {
            return lowerPicker(callExpr)
        }
        if componentName == "NavigationLink" {
            return lowerNavigationLink(callExpr)
        }
        if componentName == "Slider" || componentName == "Stepper" {
            return lowerRangeControl(callExpr, component: componentName)
        }
        // Validate runtime capabilities
        let isRuntimeView = context.componentRegistry.definition(for: componentName)?.kind == .runtimeView
        let isSupported = context.capabilityRegistry.supportsComponent(componentName)
        
        if isRuntimeView && !isSupported {
            context.addDiagnostic("not yet supported: view \(componentName)", at: callExpr)
        } else if isRuntimeView {
            context.markComponentUsed(componentName)  // imported from @swiftuijs/ui
        }

        if let props = context.viewProps[componentName] {
            context.use(componentName)
            return lowerCustomViewCall(callExpr, componentName: componentName, props: props)
        }

        var properties: [IRProperty] = []
        for (index, arg) in callExpr.arguments.enumerated() {
            let propName: String
            if let label = arg.label {
                propName = label.text
            } else {
                // Map positional arguments to properties
                switch componentName {
                case "Text": propName = "content"
                case "Button" where index == 0: propName = "title"
                case "TextField" where index == 0, "SecureField" where index == 0: propName = "placeholder"
                case "Toggle" where index == 0: propName = "label"
                case "Section" where index == 0: propName = "header"
                default: propName = "arg\(index)"
                }
            }

            // Validate property (an unsupported view is already reported as a whole)
            if !(isRuntimeView && !isSupported),
               !context.capabilityRegistry.supportsProperty(propName, on: componentName) {
                let argument = arg.label.map { "argument '\($0.text):'" } ?? "unlabeled argument \(index + 1)"
                context.addDiagnostic("not yet supported: \(componentName) \(argument)", at: arg)
            }

            // Two-way bindings: $state -> value + onChange calling the React setter
            if Self.bindingProperty[componentName] == propName {
                properties += lowerBinding(arg.expression, for: componentName)
                continue
            }

            var value = exprLowerer.lower(arg.expression)
            if propName == "alignment" {
                // SwiftUI .topLeading -> @swiftuijs/ui "top-leading"
                if let member = arg.expression.as(MemberAccessExprSyntax.self), member.base == nil,
                   let alignment = Self.alignments[member.declName.baseName.text],
                   // @swiftuijs/ui 0.1.4 ZStack (CSS grid) ignores horizontal alignment.
                   !(componentName == "ZStack" && (alignment.contains("leading") || alignment.contains("trailing"))) {
                    value = .stringLiteral(alignment)
                } else {
                    context.addDiagnostic(
                        "not yet supported: alignment \(arg.expression.trimmedDescription)", at: arg.expression)
                }
            }
            // Button(action: { … }) -> onClick; Button(role: .destructive) -> buttonRole
            let emittedName = componentName == "Button" && propName == "action" ? "onClick"
                : componentName == "Button" && propName == "role" ? "buttonRole" : propName
            properties.append(IRProperty(name: emittedName, value: value))
        }
        
        var children: [IRViewNode] = []
        var statements: [IRStatement] = []

        // Handle trailing closure
        if let trailingClosure = callExpr.trailingClosure, let stmtLowerer {
            let hasAction = callExpr.arguments.contains { $0.label?.text == "action" }
            if componentName == "Button" && !hasAction {
                // Button("Title") { action }: the closure is its action
                statements = trailingClosure.statements.map { stmtLowerer.lowerCodeBlockItem($0) }
            } else {
                children = lowerViewContent(trailingClosure.statements, in: componentName)
            }
        }
        
        if componentName == "Toggle" {
            return lowerToggle(properties, callExpr: callExpr)
        }
        if componentName == "NavigationStack" {
            return lowerNavigationStack(children)
        }
        if componentName == "Section" {
            // Section("Title") { … }: the title is a Text header; header: takes a view already
            properties = properties.map { property in
                if property.name == "header", !property.value.isView {
                    context.markComponentUsed("Text")
                    let text = IRViewNode(componentName: "Text", properties: [IRProperty(name: "content", value: property.value)])
                    return IRProperty(name: "header", value: .view(text))
                }
                return property
            }
        }
        if componentName == "List" {
            // SwiftUI's List takes all the width offered, even inside a leading-aligned stack
            let fill = IRModifier(name: "frame", arguments: [])
            fill.effects = [.style(key: "alignSelf", value: .stringLiteral("stretch"))]
            return IRViewNode(componentName: "List", properties: properties, modifiers: [fill], children: children)
        }

        return IRViewNode(
            componentName: componentName,
            properties: properties,
            modifiers: [],
            children: children,
            statements: statements
        )
    }

    /// The views in a view builder body (a container's closure or an `if` branch).
    /// Supports view expressions and `if`/`else`; anything else is reported.
    func lowerViewContent(_ items: CodeBlockItemListSyntax, in container: String) -> [IRViewNode] {
        items.compactMap { item -> IRViewNode? in
            let expr = item.item.as(ExprSyntax.self) ?? item.item.as(ExpressionStmtSyntax.self)?.expression
            if let ifExpr = expr?.as(IfExprSyntax.self) {
                return lowerViewIf(ifExpr, in: container)
            }
            if let switchExpr = expr?.as(SwitchExprSyntax.self) {
                return lowerViewSwitch(switchExpr, in: container)
            }
            if let expr, let view = lowerViewExpression(expr) {
                return view
            }
            context.addDiagnostic("not yet supported: \(item.item.kind) in \(container) content", at: item)
            return nil
        }
    }

    /// `ForEach(items)` (Identifiable: key `item.id`), `ForEach(items, id: \.self | \.name)`
    /// or `ForEach(0..<n)`, with one view (or an `if` of single views) per item.
    private func lowerForEach(_ callExpr: FunctionCallExprSyntax) -> IRViewNode? {
        let args = Array(callExpr.arguments)
        guard let first = args.first, first.label == nil, args.count <= 2,
              let closure = callExpr.trailingClosure, callExpr.additionalTrailingClosures.isEmpty else {
            context.addDiagnostic("not yet supported: ForEach form", at: callExpr)
            return nil
        }
        guard let parameter = forEachParameter(closure) else {
            context.addDiagnostic("not yet supported: ForEach closure without a named parameter", at: closure)
            return nil
        }

        // Data and key
        var data: IRExpression
        var key: IRExpression = .memberAccess(base: .identifier(parameter), member: "id", kind: .instance)
        if let range = first.expression.as(InfixOperatorExprSyntax.self),
           range.operator.as(BinaryOperatorExprSyntax.self)?.operator.text == "..<",
           range.leftOperand.as(IntegerLiteralExprSyntax.self)?.literal.text == "0" {
            // 0..<n -> Array.from({ length: n }, (_, i) => i)
            data = .functionCall(callee: .identifier("Array.from"), arguments: [
                IRArgument(value: .dictionary([("length", exprLowerer.lower(range.rightOperand))])),
                IRArgument(value: .closure(IRClosureExpression(
                    parameters: [IRClosureParameter(name: "_"), IRClosureParameter(name: "i")],
                    body: [.expression(.identifier("i"))]))),
            ])
            key = .identifier(parameter)
        } else {
            data = exprLowerer.lower(first.expression)
            // ForEach(Theme.allCases): each case is its own identity
            if let member = first.expression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "allCases",
               let enumName = member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text, context.enumTypes[enumName] != nil {
                key = .identifier(parameter)
            }
        }
        if args.count == 2 {
            guard args[1].label?.text == "id", let keyPath = args[1].expression.as(KeyPathExprSyntax.self),
                  keyPath.root == nil, keyPath.components.count == 1,
                  let property = keyPath.components.first?.component.as(KeyPathPropertyComponentSyntax.self) else {
                context.addDiagnostic("not yet supported: ForEach id \(args[1].trimmedDescription)", at: args[1])
                return nil
            }
            let name = property.declName.baseName.text
            key = name == "self" ? .identifier(parameter) : .memberAccess(base: .identifier(parameter), member: name, kind: .instance)
        }

        // One view per item, keyed for React
        let views = lowerViewContent(closure.statements, in: "ForEach")
        guard views.count == 1, let content = views.first, addKey(key, to: content) else {
            context.addDiagnostic("not yet supported: ForEach item with several views", at: closure)
            return nil
        }
        return IRForEachViewNode(data: data, parameter: parameter, content: content, key: key)
    }

    private func forEachParameter(_ closure: ClosureExprSyntax) -> String? {
        guard let clause = closure.signature?.parameterClause else { return nil }
        if let shorthand = clause.as(ClosureShorthandParameterListSyntax.self), shorthand.count == 1 {
            return shorthand.first?.name.text
        }
        if let parameters = clause.as(ClosureParameterClauseSyntax.self), parameters.parameters.count == 1,
           parameters.parameters.first?.type == nil {
            return parameters.parameters.first?.firstName.text
        }
        return nil
    }

    /// Puts `key` on the element each item renders (on every branch of a conditional).
    private func addKey(_ key: IRExpression, to view: IRViewNode) -> Bool {
        if let conditional = view as? IRConditionalViewNode {
            let branches = [conditional.thenViews] + (conditional.elseViews.map { [$0] } ?? [])
            return branches.allSatisfy { $0.count <= 1 && $0.allSatisfy { addKey(key, to: $0) } }
        }
        if view is IRForEachViewNode { return false }
        view.properties.insert(IRProperty(name: "key", value: key), at: 0)
        return true
    }

    /// `switch x { case .a: A; default: B }` in view content -> nested conditional view nodes.
    private func lowerViewSwitch(_ switchExpr: SwitchExprSyntax, in container: String) -> IRViewNode? {
        guard let stmtLowerer else { return nil }
        var chain: [IRViewNode]? = nil
        for branch in stmtLowerer.switchBranches(switchExpr).reversed() {
            let views = lowerViewContent(branch.body, in: container)
            if let condition = branch.condition {
                chain = [IRConditionalViewNode(condition: condition, thenViews: views, elseViews: chain)]
            } else {
                chain = views  // default
            }
        }
        guard let chain else { return nil }
        // Only a default case: its views, unconditionally
        return chain.count == 1 ? chain[0] : IRConditionalViewNode(condition: .boolLiteral(true), thenViews: chain, elseViews: nil)
    }

    /// `if cond { A } else if other { B } else { C }` -> nested conditional view nodes.
    private func lowerViewIf(_ ifExpr: IfExprSyntax, in container: String) -> IRViewNode? {
        guard let stmtLowerer else { return nil }
        let condition = stmtLowerer.lowerConditionList(ifExpr.conditions)
        let thenViews = lowerViewContent(ifExpr.body.statements, in: container)
        var elseViews: [IRViewNode]?
        if let elseIf = ifExpr.elseBody?.as(IfExprSyntax.self) {
            elseViews = lowerViewIf(elseIf, in: container).map { [$0] }
        } else if let elseBlock = ifExpr.elseBody?.as(CodeBlockSyntax.self) {
            elseViews = lowerViewContent(elseBlock.statements, in: container)
        }
        return IRConditionalViewNode(condition: condition, thenViews: thenViews, elseViews: elseViews)
    }

    /// `Row(title: "x") { action() }` for a View declared in this file. Labels must name its
    /// props (Swift's memberwise init); a trailing closure fills the last function-typed prop.
    private func lowerCustomViewCall(_ callExpr: FunctionCallExprSyntax, componentName: String,
                                     props: [IRClosureParameter]) -> IRViewNode {
        var remaining = props
        var properties: [IRProperty] = []
        for arg in callExpr.arguments {
            guard let label = arg.label?.text, let index = remaining.firstIndex(where: { $0.name == label }) else {
                context.addDiagnostic("not yet supported: \(componentName) argument \(arg.trimmedDescription)", at: arg)
                continue
            }
            if remaining[index].isBinding {
                properties += lowerBindingArgument(arg.expression, name: label)
            } else {
                properties.append(IRProperty(name: label, value: exprLowerer.lower(arg.expression)))
            }
            remaining.remove(at: index)
        }
        if let closure = callExpr.trailingClosure {
            if let prop = remaining.last(where: { $0.type == "() => void" }) {
                properties.append(IRProperty(name: prop.name, value: exprLowerer.lower(ExprSyntax(closure))))
            } else {
                context.addDiagnostic("not yet supported: trailing closure for \(componentName)", at: closure)
            }
        }
        if !callExpr.additionalTrailingClosures.isEmpty {
            context.addDiagnostic("not yet supported: multiple trailing closures", at: callExpr.additionalTrailingClosures)
        }
        return IRViewNode(componentName: componentName, properties: properties, modifiers: [], children: [], statements: [])
    }

    /// A `$binding` passed to a child View's @Binding: the value plus a `setName` prop. A whole
    /// variable passes its setter; a path (`$profile.size`) passes a setter that stores a value
    /// or applies an updater function, so the child's functional updates still compose.
    private func lowerBindingArgument(_ expr: ExprSyntax, name: String) -> [IRProperty] {
        guard let binding = resolveBinding(expr) else { return [] }
        let setter: IRExpression
        if let rootSetter = binding.rootSetter {
            setter = rootSetter
        } else {
            let resolved = IRExpression.ternary(
                condition: .identifier("typeof next === \"function\""),
                thenExpr: .functionCall(callee: .identifier("next"), arguments: [IRArgument(value: binding.value)]),
                elseExpr: .identifier("next"))
            setter = .closure(IRClosureExpression(
                parameters: [IRClosureParameter(name: "next")], body: [.expression(binding.assign(resolved))]))
        }
        return [IRProperty(name: name, value: binding.value),
                IRProperty(name: FileEmitter.setterName(name), value: setter)]
    }

    /// NavigationStack { content.navigationTitle("T") } -> NavigationStack (full window height)
    /// > StandardPage(navigationTitle: "T") > content, the swiftuijs page structure.
    private func lowerNavigationStack(_ children: [IRViewNode]) -> IRViewNode {
        let page = standardPage(id: "root", children)
        let fullHeight = IRModifier(name: "frame", arguments: [])
        fullHeight.effects = [.style(key: "height", value: .stringLiteral("100dvh"))]
        return IRViewNode(componentName: "NavigationStack", modifiers: [fullHeight], children: [page])
    }

    /// A swiftuijs StandardPage around `children`, with a `.navigationTitle` on one of them moved
    /// onto the page (where swiftuijs renders the navigation bar).
    func standardPage(id: String, _ children: [IRViewNode]) -> IRViewNode {
        var pageProperties = [IRProperty(name: "id", value: .stringLiteral(id))]
        for child in children {
            if let title = Self.takeNavigationTitle(from: child) {
                pageProperties.append(IRProperty(name: "navigationTitle", value: title))
            }
        }
        context.markComponentUsed("StandardPage")
        return IRViewNode(componentName: "StandardPage", properties: pageProperties, children: children)
    }

    /// Removes a `.navigationTitle` modifier from `view` and returns its title.
    static func takeNavigationTitle(from view: IRViewNode) -> IRExpression? {
        takeAttribute("navigationTitle", from: view)
    }

    /// Removes a modifier that lowered to the `name` attribute (e.g. .navigationTitle,
    /// .onAppear) from `view` and returns its value.
    static func takeAttribute(_ name: String, from view: IRViewNode) -> IRExpression? {
        if view.componentName.isEmpty, type(of: view) == IRViewNode.self, let presented = view.children.first {
            return takeAttribute(name, from: presented)  // a view with a sheet/alert attached
        }
        for modifier in view.modifiers {
            if let index = modifier.effects.firstIndex(where: {
                if case .attribute(name, _) = $0 { return true }
                return false
            }), case .attribute(_, let value) = modifier.effects[index] {
                modifier.effects.remove(at: index)
                return value
            }
        }
        return nil
    }

    /// Whether any view in the tree still carries the `name` attribute.
    static func containsAttribute(_ name: String, in view: IRViewNode) -> Bool {
        let own = view.modifiers.contains { $0.effects.contains {
            if case .attribute(name, _) = $0 { return true }
            return false
        } }
        var children = view.children
        if let conditional = view as? IRConditionalViewNode { children += conditional.thenViews + (conditional.elseViews ?? []) }
        if let forEach = view as? IRForEachViewNode { children.append(forEach.content) }
        return own || children.contains { containsAttribute(name, in: $0) }
    }

    /// NavigationLink("Title") { Destination }, NavigationLink(destination: D) { Label }, or
    /// NavigationLink { Destination } label: { Label } -> swiftuijs NavigationLink whose
    /// destination renders a page. A View that sets its own .navigationTitle is already a page.
    private func lowerNavigationLink(_ callExpr: FunctionCallExprSyntax) -> IRViewNode? {
        let args = Array(callExpr.arguments)
        var destination: [IRViewNode] = []
        var label: [IRViewNode] = []
        if args.count == 1, args[0].label == nil, let content = callExpr.trailingClosure {
            label = [IRViewNode(componentName: "Text", properties: [IRProperty(name: "content", value: exprLowerer.lower(args[0].expression))])]
            context.markComponentUsed("Text")
            destination = lowerViewContent(content.statements, in: "NavigationLink")
        } else if args.count == 1, args[0].label?.text == "destination", let content = callExpr.trailingClosure {
            destination = lowerViewExpression(args[0].expression).map { [$0] } ?? []
            label = lowerViewContent(content.statements, in: "NavigationLink")
        } else if args.isEmpty, let content = callExpr.trailingClosure,
                  let labelClosure = callExpr.additionalTrailingClosures.first, labelClosure.label.text == "label" {
            destination = lowerViewContent(content.statements, in: "NavigationLink")
            label = lowerViewContent(labelClosure.closure.statements, in: "NavigationLink")
        } else {
            context.addDiagnostic("not yet supported: NavigationLink form", at: callExpr)
            return nil
        }
        guard !destination.isEmpty else { return nil }

        context.navigationPageCount += 1
        let isOwnPage = destination.count == 1 && context.pageViews.contains(destination[0].componentName)
        let page = isOwnPage ? destination[0] : standardPage(id: "page-\(context.navigationPageCount)", destination)
        context.markComponentUsed("NavigationLink")
        return IRViewNode(componentName: "NavigationLink",
                          properties: [IRProperty(name: "destination", value: .view(page))],
                          children: label)
    }

    /// Image(systemName: "star") -> <StarIcon /> from lucide-react, sized like the text around it.
    /// A ternary of two symbol names becomes a conditional between two icons.
    private func lowerImage(_ callExpr: FunctionCallExprSyntax) -> IRViewNode? {
        guard callExpr.arguments.count == 1, let arg = callExpr.arguments.first,
              arg.label?.text == "systemName", callExpr.trailingClosure == nil else {
            context.addDiagnostic("not yet supported: Image form (only Image(systemName:))", at: callExpr)
            return nil
        }
        if let ternary = arg.expression.as(TernaryExprSyntax.self) {
            guard let thenIcon = icon(ternary.thenExpression), let elseIcon = icon(ternary.elseExpression) else { return nil }
            return IRConditionalViewNode(condition: exprLowerer.lower(ternary.condition),
                                         thenViews: [thenIcon], elseViews: [elseIcon])
        }
        return icon(arg.expression)
    }

    /// The Lucide icon for a literal SF Symbol name; unknown or computed names are reported.
    private func icon(_ expr: ExprSyntax) -> IRViewNode? {
        guard let literal = expr.as(StringLiteralExprSyntax.self), literal.segments.count == 1,
              let name = literal.segments.first?.as(StringSegmentSyntax.self)?.content.text else {
            context.addDiagnostic("not yet supported: non-literal SF Symbol name", at: expr)
            return nil
        }
        guard let component = SFSymbols.lucideIcon(for: name) else {
            context.addDiagnostic("not yet supported: SF Symbol \"\(name)\" (no icon mapping yet)", at: expr)
            return nil
        }
        context.usedIcons.insert(component)
        return IRViewNode(componentName: component, properties: [
            IRProperty(name: "size", value: .stringLiteral("1em")),
            IRProperty(name: "aria-hidden", value: .boolLiteral(true)),
        ])
    }

    /// Label("Title", systemImage: "star") -> <Label title="Title" icon={<StarIcon />} />
    private func lowerLabel(_ callExpr: FunctionCallExprSyntax) -> IRViewNode? {
        let args = Array(callExpr.arguments)
        guard args.count == 2, args[0].label == nil, args[1].label?.text == "systemImage",
              callExpr.trailingClosure == nil, let iconNode = icon(args[1].expression) else {
            if !(args.count == 2 && args[1].label?.text == "systemImage") {
                context.addDiagnostic("not yet supported: Label form (only Label(_:systemImage:))", at: callExpr)
            }
            return nil
        }
        context.markComponentUsed("Label")
        return IRViewNode(componentName: "Label", properties: [
            IRProperty(name: "title", value: exprLowerer.lower(args[0].expression)),
            IRProperty(name: "icon", value: .view(iconNode)),
        ])
    }

    /// The SwiftUI argument that takes a Binding, per component.
    private static let bindingProperty = ["TextField": "text", "SecureField": "text", "Toggle": "isOn"]

    /// A `$binding` expression resolved to the value it reads and how to write it.
    struct ResolvedBinding {
        /// Reads the current value, e.g. `profile.name`
        let value: IRExpression
        /// The bare React setter when the binding is a whole @State/@Binding variable
        let rootSetter: IRExpression?

        /// An expression that stores `newValue`; StateLoweringPass turns it into a setter call.
        func assign(_ newValue: IRExpression) -> IRExpression {
            .assignment(target: value, value: newValue)
        }
    }

    /// `$name`, `$name.field` or `$name[i]`, rooted at a @State variable or @Binding prop of
    /// this View. Other bindings (`.constant`, custom Binding(get:set:)) are reported.
    func resolveBinding(_ expr: ExprSyntax) -> ResolvedBinding? {
        func path(_ expr: ExprSyntax) -> IRExpression? {
            if let ref = expr.as(DeclReferenceExprSyntax.self), ref.baseName.text.hasPrefix("$") {
                let name = String(ref.baseName.text.dropFirst())
                return context.mutableState.contains(name) ? .identifier(name) : nil
            }
            if let member = expr.as(MemberAccessExprSyntax.self), let base = member.base {
                return path(base).map { .memberAccess(base: $0, member: member.declName.baseName.text, kind: .instance) }
            }
            if let sub = expr.as(SubscriptCallExprSyntax.self), let index = sub.arguments.first, sub.arguments.count == 1 {
                return path(sub.calledExpression).map { .subscript(base: $0, index: exprLowerer.lower(index.expression)) }
            }
            return nil
        }
        guard let value = path(expr) else {
            context.addDiagnostic("not yet supported: binding \(expr.trimmedDescription)", at: expr)
            return nil
        }
        var rootSetter: IRExpression?
        if case .identifier(let name) = value { rootSetter = .identifier(FileEmitter.setterName(name)) }
        return ResolvedBinding(value: value, rootSetter: rootSetter)
    }

    /// A control's binding argument -> swiftuijs value/onChange props.
    private func lowerBinding(_ expr: ExprSyntax, for component: String) -> [IRProperty] {
        guard let binding = resolveBinding(expr) else { return [] }
        let handler = { (parameter: String, newValue: IRExpression) in
            IRExpression.closure(IRClosureExpression(
                parameters: [IRClosureParameter(name: parameter)], body: [.expression(binding.assign(newValue))]))
        }
        if component == "Toggle" {
            // swiftuijs Toggle: onChange(value: boolean)
            return [IRProperty(name: "isOn", value: binding.value),
                    IRProperty(name: "onChange", value: binding.rootSetter ?? handler("value", .identifier("value")))]
        }
        // swiftuijs TextField/SecureField: onChange(event) -> store event.target.value
        let typed = IRExpression.memberAccess(
            base: .memberAccess(base: .identifier("e"), member: "target", kind: .instance),
            member: "value", kind: .instance)
        return [IRProperty(name: "value", value: binding.value), IRProperty(name: "onChange", value: handler("e", typed))]
    }

    /// SwiftUI `Toggle("Label", isOn:)` shows the label leading and the switch trailing; swiftuijs
    /// Toggle has no label, so emit HStack { Text(label) Spacer() Toggle(aria-label:) }.
    private func lowerToggle(_ properties: [IRProperty], callExpr: FunctionCallExprSyntax) -> IRViewNode {
        if let closure = callExpr.trailingClosure {
            context.addDiagnostic("not yet supported: Toggle with a label closure", at: closure)
        }
        guard let label = properties.first(where: { $0.name == "label" })?.value else {
            return IRViewNode(componentName: "Toggle", properties: properties, modifiers: [], children: [], statements: [])
        }
        return labeledRow(label, control: IRViewNode(
            componentName: "Toggle", properties: properties.filter { $0.name != "label" }))
    }

    /// SwiftUI controls show their label leading and the control trailing; swiftuijs controls
    /// have no label, so emit HStack { Text(label) Spacer() control(aria-label:) }.
    private func labeledRow(_ label: IRExpression, control: IRViewNode) -> IRViewNode {
        for name in ["HStack", "Text", "Spacer"] { context.markComponentUsed(name) }
        control.properties.insert(IRProperty(name: "aria-label", value: label), at: 0)
        return IRViewNode(
            componentName: "HStack",
            properties: [IRProperty(name: "alignment", value: .stringLiteral("center"))],
            children: [
                IRViewNode(componentName: "Text", properties: [IRProperty(name: "content", value: label)]),
                IRViewNode(componentName: "Spacer"),
                control,
            ])
    }

    /// Picker("Label", selection: $x) { Text("A").tag(a) … } or { ForEach(items) { Text(…).tag(…) } }
    /// -> a labeled row with swiftuijs's Picker (a native select) and its `options` array.
    private func lowerPicker(_ callExpr: FunctionCallExprSyntax) -> IRViewNode? {
        let args = Array(callExpr.arguments)
        guard args.count == 2, args[0].label == nil, args[1].label?.text == "selection",
              let content = callExpr.trailingClosure, callExpr.additionalTrailingClosures.isEmpty,
              let binding = resolveBinding(args[1].expression) else {
            if !(args.count == 2 && args[1].label?.text == "selection") {
                context.addDiagnostic("not yet supported: Picker form (only Picker(_:selection:) { … })", at: callExpr)
            }
            return nil
        }

        // Options: static `Text(label).tag(value)` rows, or one ForEach of them
        var options: IRExpression
        let items = Array(content.statements)
        if items.count == 1,
           let forEach = (items[0].item.as(ExpressionStmtSyntax.self)?.expression ?? items[0].item.as(ExprSyntax.self))?
            .as(FunctionCallExprSyntax.self),
           forEach.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "ForEach" {
            guard let data = forEach.arguments.first?.expression, forEach.arguments.count == 1,
                  let row = forEach.trailingClosure, let parameter = forEachParameter(row), row.statements.count == 1,
                  let rowExpr = (row.statements.first?.item.as(ExpressionStmtSyntax.self)?.expression
                                 ?? row.statements.first?.item.as(ExprSyntax.self)),
                  let option = pickerOption(rowExpr, defaultValue: .identifier(parameter)) else {
                context.addDiagnostic("not yet supported: Picker content", at: content)
                return nil
            }
            options = .functionCall(
                callee: .memberAccess(base: exprLowerer.lower(data), member: "map", kind: .instance),
                arguments: [IRArgument(value: .closure(IRClosureExpression(
                    parameters: [IRClosureParameter(name: parameter)], body: [.expression(option)])))])
        } else {
            var rows: [IRExpression] = []
            for item in items {
                guard let rowExpr = item.item.as(ExpressionStmtSyntax.self)?.expression ?? item.item.as(ExprSyntax.self),
                      let option = pickerOption(rowExpr, defaultValue: nil) else {
                    context.addDiagnostic("not yet supported: Picker row \(item.trimmedDescription)", at: item)
                    return nil
                }
                rows.append(option)
            }
            options = .array(rows)
        }

        // The select reports string | number; store it back as the bound value's type
        let newValue = IRExpression.castToTypeOf(.identifier("value"), reference: binding.value)
        let onChange = IRExpression.closure(IRClosureExpression(
            parameters: [IRClosureParameter(name: "value")], body: [.expression(binding.assign(newValue))]))
        context.markComponentUsed("Picker")
        let picker = IRViewNode(componentName: "Picker", properties: [
            IRProperty(name: "selection", value: binding.value),
            IRProperty(name: "onSelectionChange", value: onChange),
            IRProperty(name: "options", value: options),
        ])
        return labeledRow(exprLowerer.lower(args[0].expression), control: picker)
    }

    /// `Text(label).tag(value)` -> `{ value, label }`; without `.tag` (ForEach rows) the item.
    private func pickerOption(_ expr: ExprSyntax, defaultValue: IRExpression?) -> IRExpression? {
        var textCall = expr.as(FunctionCallExprSyntax.self)
        var value = defaultValue
        if let call = textCall, let member = call.calledExpression.as(MemberAccessExprSyntax.self),
           member.declName.baseName.text == "tag", call.arguments.count == 1, let base = member.base {
            value = exprLowerer.lower(call.arguments.first!.expression)
            textCall = base.as(FunctionCallExprSyntax.self)
        }
        guard let value, let text = textCall, text.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Text",
              text.arguments.count == 1, let label = text.arguments.first, label.label == nil else { return nil }
        return .dictionary([("value", value), ("label", exprLowerer.lower(label.expression))])
    }

    /// Slider(value: $x, in: 0...1, step: 0.1) and Stepper("Label", value: $n, in: 1...10, step: 1)
    /// -> value / onValueChange / min / max / step.
    private func lowerRangeControl(_ callExpr: FunctionCallExprSyntax, component: String) -> IRViewNode? {
        var label: IRExpression?
        var properties: [IRProperty] = []
        var hasStep = false, hasRange = false
        for (index, arg) in callExpr.arguments.enumerated() {
            switch arg.label?.text {
            case nil where index == 0 && component == "Stepper":
                label = exprLowerer.lower(arg.expression)
            case "value":
                guard let binding = resolveBinding(arg.expression) else { return nil }
                let store = IRExpression.closure(IRClosureExpression(
                    parameters: [IRClosureParameter(name: "value")], body: [.expression(binding.assign(.identifier("value")))]))
                properties.append(IRProperty(name: "value", value: binding.value))
                properties.append(IRProperty(name: "onValueChange", value: binding.rootSetter ?? store))
            case "in":
                guard let range = arg.expression.as(InfixOperatorExprSyntax.self),
                      range.operator.as(BinaryOperatorExprSyntax.self)?.operator.text == "..." else {
                    context.addDiagnostic("not yet supported: \(component) range \(arg.expression.trimmedDescription)", at: arg)
                    return nil
                }
                hasRange = true
                properties.append(IRProperty(name: "min", value: exprLowerer.lower(range.leftOperand)))
                properties.append(IRProperty(name: "max", value: exprLowerer.lower(range.rightOperand)))
            case "step":
                hasStep = true
                properties.append(IRProperty(name: "step", value: exprLowerer.lower(arg.expression)))
            default:
                context.addDiagnostic("not yet supported: \(component) argument \(arg.trimmedDescription)", at: arg)
                return nil
            }
        }
        if callExpr.trailingClosure != nil {
            context.addDiagnostic("not yet supported: \(component) with a label closure", at: callExpr)
            return nil
        }
        if component == "Slider" {
            // SwiftUI sliders default to 0...1 and are continuous; an HTML range steps by 1.
            // ponytail: fixed 0.01 step when none is given; derive from the range if it matters.
            if !hasRange {
                properties += [IRProperty(name: "min", value: .numberLiteral(0)), IRProperty(name: "max", value: .numberLiteral(1))]
            }
            if !hasStep { properties.append(IRProperty(name: "step", value: .numberLiteral(0.01))) }
        }
        context.markComponentUsed(component)
        let control = IRViewNode(componentName: component, properties: properties)
        return label.map { labeledRow($0, control: control) } ?? control
    }
    
    private func lowerIRExpressionToView(_ expr: IRExpression) -> IRViewNode? {
        if case .view(let node) = expr {
            return node
        }
        return nil
    }
    
    public func lowerViewExpression(_ exprSyntax: ExprSyntaxProtocol) -> IRViewNode? {
        var baseExpr = exprSyntax
        var modifierStack: [FunctionCallExprSyntax] = []
        
        while let funcCall = baseExpr.as(FunctionCallExprSyntax.self) {
            modifierStack.append(funcCall)
            
            if let nextBase = funcCall.calledExpression.as(MemberAccessExprSyntax.self),
               let base = nextBase.base {
                baseExpr = base
            } else {
                break
            }
        }
        
        guard let baseViewCall = baseExpr.as(FunctionCallExprSyntax.self) else {
            return nil
        }
        
        guard let viewNode = lowerViewCall(baseViewCall) else {
            return nil
        }
        
        // All modifiers become one style object, which matches SwiftUI only when they run in
        // box order (padding, frame, background, cornerRadius) and set each property once.
        var styledKeys: Set<String> = []
        var lastRank = 0
        var presented: [IRViewNode] = []  // sheets and alerts attached to this view
        for i in stride(from: modifierStack.count - 1, through: 0, by: -1) {
            let modifierCall = modifierStack[i]

            let modifierName = modifierCall.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
            if modifierName == "sheet" || modifierName == "alert" {
                if let node = modifierName == "sheet" ? lowerSheet(modifierCall) : lowerAlert(modifierCall) {
                    presented.append(node)
                }
                continue
            }
            
            if let modifier = modifierLowerer.lower(modifierCall) {
                let keys = Set(modifier.effects.compactMap { effect -> String? in
                    if case .style(let key, _) = effect { return key }
                    return nil
                })
                let rank = Self.boxOrder[modifier.name] ?? lastRank
                if rank < lastRank || !styledKeys.isDisjoint(with: keys) {
                    let anchor = modifierCall.calledExpression.as(MemberAccessExprSyntax.self)?.period
                    context.addDiagnostic(
                        "not yet supported: .\(modifier.name) in this position (SwiftUI modifier order)",
                        at: anchor.map(Syntax.init) ?? Syntax(modifierCall))
                }
                styledKeys.formUnion(keys)
                lastRank = max(lastRank, rank)
                if modifier.name == "disabled", !["Button", "TextField", "SecureField", "Toggle"].contains(viewNode.componentName) {
                    // swiftuijs controls take `disabled`; SwiftUI disabling a whole container has no single prop
                    context.addDiagnostic("not yet supported: .disabled on \(viewNode.componentName.isEmpty ? "this view" : viewNode.componentName)", at: modifierCall)
                }
                viewNode.applyModifier(modifier)
            }
        }

        if !presented.isEmpty {
            return IRViewNode(componentName: "", children: [viewNode] + presented)
        }
        return viewNode
    }

    /// .sheet(isPresented: $show) { content } -> <Sheet isPresented onDismiss>content</Sheet>
    private func lowerSheet(_ call: FunctionCallExprSyntax) -> IRViewNode? {
        let args = Array(call.arguments)
        guard args.count == 1, args[0].label?.text == "isPresented", let content = call.trailingClosure,
              call.additionalTrailingClosures.isEmpty, let binding = resolveBinding(args[0].expression) else {
            context.addDiagnostic("not yet supported: .sheet form (only .sheet(isPresented:) { … })", at: call)
            return nil
        }
        context.markComponentUsed("Sheet")
        return IRViewNode(componentName: "Sheet", properties: [
            IRProperty(name: "isPresented", value: binding.value),
            IRProperty(name: "onDismiss", value: .closure(IRClosureExpression(
                parameters: [], body: [.expression(binding.assign(.boolLiteral(false)))]))),
        ], children: lowerViewContent(content.statements, in: "sheet"))
    }

    /// .alert("Title", isPresented: $x) { Button(…) … } message: { Text("…") } -> swiftuijs Alert.
    /// Every button dismisses after its action, like SwiftUI; no buttons means a single OK.
    private func lowerAlert(_ call: FunctionCallExprSyntax) -> IRViewNode? {
        let args = Array(call.arguments)
        guard args.count == 2, args[0].label == nil, args[1].label?.text == "isPresented",
              let binding = resolveBinding(args[1].expression) else {
            context.addDiagnostic("not yet supported: .alert form (only .alert(_:isPresented:) { … })", at: call)
            return nil
        }
        let dismiss = IRStatement.expression(binding.assign(.boolLiteral(false)))
        var buttons: [IRExpression] = []
        for item in call.trailingClosure?.statements ?? [] {
            guard let button = (item.item.as(ExpressionStmtSyntax.self)?.expression ?? item.item.as(ExprSyntax.self))?
                    .as(FunctionCallExprSyntax.self),
                  button.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Button",
                  let title = button.arguments.first, title.label == nil,
                  button.arguments.count <= 2, let action = button.trailingClosure else {
                context.addDiagnostic("not yet supported: alert action \(item.trimmedDescription)", at: item)
                continue
            }
            var fields: [(String, IRExpression)] = [("label", exprLowerer.lower(title.expression))]
            if button.arguments.count == 2 {
                let role = Array(button.arguments)[1]
                guard role.label?.text == "role" else {
                    context.addDiagnostic("not yet supported: alert button argument \(role.trimmedDescription)", at: role)
                    continue
                }
                fields.append(("style", exprLowerer.lower(role.expression)))
            }
            let body = (stmtLowerer.map { lowerer in action.statements.map { lowerer.lowerCodeBlockItem($0) } } ?? []) + [dismiss]
            fields.append(("action", .closure(IRClosureExpression(parameters: [], body: body))))
            buttons.append(.dictionary(fields))
        }
        if buttons.isEmpty {
            buttons = [.dictionary([("label", .stringLiteral("OK")),
                                    ("action", .closure(IRClosureExpression(parameters: [], body: [dismiss])))])]
        }

        var properties = [
            IRProperty(name: "title", value: exprLowerer.lower(args[0].expression)),
            IRProperty(name: "isVisible", value: binding.value),
            IRProperty(name: "onDismiss", value: .closure(IRClosureExpression(parameters: [], body: [dismiss]))),
            IRProperty(name: "buttons", value: .array(buttons)),
        ]
        for extra in call.additionalTrailingClosures {
            guard extra.label.text == "message", extra.closure.statements.count == 1,
                  let text = (extra.closure.statements.first?.item.as(ExpressionStmtSyntax.self)?.expression
                              ?? extra.closure.statements.first?.item.as(ExprSyntax.self))?.as(FunctionCallExprSyntax.self),
                  text.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Text",
                  let message = text.arguments.first, text.arguments.count == 1 else {
                context.addDiagnostic("not yet supported: alert \(extra.label.text) content", at: extra)
                continue
            }
            properties.append(IRProperty(name: "message", value: exprLowerer.lower(message.expression)))
        }
        context.markComponentUsed("Alert")
        return IRViewNode(componentName: "Alert", properties: properties)
    }
    
    /// Order in which box modifiers flatten correctly onto one element.
    private static let boxOrder: [String: Int] = ["padding": 1, "frame": 2, "background": 3, "cornerRadius": 4]

    /// SwiftUI Alignment / HorizontalAlignment / VerticalAlignment -> @swiftuijs/ui EAlignment.
    private static let alignments: [String: String] = [
        "leading": "leading", "center": "center", "trailing": "trailing",
        "top": "top", "bottom": "bottom",
        "topLeading": "top-leading", "topTrailing": "top-trailing",
        "bottomLeading": "bottom-leading", "bottomTrailing": "bottom-trailing",
    ]

    private func extractComponentName(_ exprSyntax: ExprSyntaxProtocol) -> String? {
        if let ident = exprSyntax.as(DeclReferenceExprSyntax.self) {
            return ident.baseName.text
        }
        
        if let member = exprSyntax.as(MemberAccessExprSyntax.self) {
            return member.declName.baseName.text
        }
        
        return nil
    }
}
