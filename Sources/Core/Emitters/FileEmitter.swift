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
        if file.components.contains(where: { !$0.stateVariables.isEmpty }) {
            sections.append("'use client';\nimport { useState } from 'react';")
        } else {
            sections.append("'use client';")
        }
        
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
    
    public func emit(_ component: IRComponent) -> String {
        var result = ""
        // ({ title, onTap }: { title: string; onTap: () => void })
        let params = component.props.isEmpty ? "" :
            "{ \(component.props.map(\.name).joined(separator: ", ")) }: { "
            + component.props.map { "\($0.name): \($0.type ?? "unknown")" }.joined(separator: "; ") + " }"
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
