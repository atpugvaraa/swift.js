import Foundation

/// Emits a single Swift lowered file as TypeScript/JSX source
public final class FileEmitter {
    private let context = EmitterContext()
    private let exprEngine: ExpressionEmissionEngine
    private let viewEmitter: ViewEmitter
    private let statementEmitter: StatementEmitter
    
    public init() {
        self.exprEngine = ExpressionEmissionEngine()
        self.statementEmitter = StatementEmitter(exprEngine: exprEngine, context: context)
        self.exprEngine.statementEmitter = statementEmitter
        self.viewEmitter = ViewEmitter(exprEngine: exprEngine, statementEmitter: statementEmitter)
    }
    
    public func emit(_ file: IRFile) -> String {
        var sections: [String] = []
        
        // SwiftUI views are interactive (handlers, state), so every generated module is a
        // client component; a server component would reject event handler props.
        var hooks: [String] = []
        if file.components.contains(where: { !$0.onAppear.isEmpty || !$0.onDisappear.isEmpty }) { hooks.append("useEffect") }
        if file.components.contains(where: { !$0.stateVariables.isEmpty }) { hooks.append("useState") }
        sections.append("'use client';" + (hooks.isEmpty ? "" : "\nimport { \(hooks.joined(separator: ", ")) } from 'react';"))
        
        // Imports
        for imp in file.imports where !imp.items.isEmpty {
            sections.append("import { \(imp.items.joined(separator: ", ")) } from '\(imp.module)';")
        }
        
        // Top-level statements
        if !file.statements.isEmpty {
            sections.append(file.statements.map(statementEmitter.emit).joined(separator: "\n"))
        }
        
        // Components
        for component in file.components {
            sections.append(emit(component))
        }
        
        return sections.joined(separator: "\n\n")
    }
    
    static func setterName(_ name: String) -> String {
        "set" + name.prefix(1).uppercased() + name.dropFirst()
    }

    public func emit(_ component: IRComponent) -> String {
        var result = ""
        // ({ title, onTap }: { title: string; onTap: () => void })
        // A @Binding prop is the value plus a setter taking a value or an updater function
        let props = component.props.flatMap { prop -> [(name: String, type: String)] in
            let type = prop.type ?? "unknown"
            guard prop.isBinding else { return [(prop.name, type)] }
            return [(prop.name, type),
                    (Self.setterName(prop.name), "(value: \(type) | ((current: \(type)) => \(type))) => void")]
        }
        let params = props.isEmpty ? "" :
            "{ \(props.map(\.name).joined(separator: ", ")) }: { "
            + props.map { "\($0.name): \($0.type)" }.joined(separator: "; ") + " }"
        if component.isDefaultExport {
            result += "export default function \(component.name)(\(params)) {\n"
        } else {
            result += "export const \(component.name) = (\(params)) => {\n"
        }
        context.indent()
        
        // State Hooks
        for stateVariable in component.stateVariables {
            let setterName = "set" + stateVariable.name.prefix(1).uppercased() + stateVariable.name.dropFirst()
            let initialValue = exprEngine.emit(stateVariable.initialValue)
            result += "\(context.linePrefix())const [\(stateVariable.name), \(setterName)] = useState\(stateVariable.typeScriptType.map { "<\($0)>" } ?? "")(\(initialValue));\n"
        }
        
        // Computed properties and methods
        for declaration in component.declarations {
            result += statementEmitter.emit(declaration) + "\n"
        }

        // .onAppear / .onDisappear: a mount effect and its cleanup
        if !component.onAppear.isEmpty || !component.onDisappear.isEmpty {
            result += "\(context.linePrefix())useEffect(() => {\n"
            context.indent()
            for statement in component.onAppear { result += statementEmitter.emit(statement) + "\n" }
            if !component.onDisappear.isEmpty {
                result += "\(context.linePrefix())return () => {\n"
                context.indent()
                for statement in component.onDisappear { result += statementEmitter.emit(statement) + "\n" }
                context.outdent()
                result += "\(context.linePrefix())};\n"
            }
            context.outdent()
            result += "\(context.linePrefix())}, []);\n"
        }

        // Component Body
        if let body = component.body {
            result += "\n\(context.linePrefix())return (\n"
            context.indent()
            // A conditional or mapped root is a `{…}` expression, which needs an enclosing fragment
            let root = viewEmitter.emit(body)
            result += "\(context.linePrefix())\(root.hasPrefix("{") ? "<>\(root)</>" : root)\n"
            context.outdent()
            result += "\(context.linePrefix()));\n"
        }
        
        context.outdent()
        result += "}\n"
        return result
    }
}
