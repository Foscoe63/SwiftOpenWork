import Foundation
import SwiftOpenWorkCore

/// The files that ship beside a skill's `SKILL.md` (`references/`, `scripts/`, `assets/`), and the checks
/// from the Agent Skills specification (agentskills.io).
///
/// Progressive disclosure: the prompt carries only each skill's description, `skill_load` returns the
/// instructions, and those instructions say which of these files to open — so a skill can hold far more
/// than fits in one load without crowding the conversation.
public enum SkillFiles {

    public static let maxFileBytes = 200 * 1024
    static let maxListed = 60

    /// The skill's own folder, when it is a folder-style skill (`<folder>/SKILL.md`).
    public static func folder(of skill: Skill) -> String? {
        guard let path = skill.filePath, (path as NSString).lastPathComponent.lowercased() == "skill.md" else { return nil }
        return (path as NSString).deletingLastPathComponent
    }

    /// Relative paths of the files beside `SKILL.md`, two folders deep at most.
    public static func list(in folder: String, fileManager: FileManager = .default) -> [String] {
        var out: [String] = []
        func walk(_ dir: String, depth: Int) {
            guard let names = try? fileManager.contentsOfDirectory(atPath: dir).sorted() else { return }
            for name in names where !name.hasPrefix(".") && out.count < maxListed {
                let full = (dir as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fileManager.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue { if depth < 2 { walk(full, depth: depth + 1) } }
                else if !(depth == 0 && name.lowercased() == "skill.md") {
                    out.append(String(full.dropFirst(folder.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
                }
            }
        }
        walk(folder, depth: 0)
        return out
    }

    public enum ReadError: Error, Equatable { case outside, missing([String]), tooLarge(Int), notText }

    /// One file from the skill's folder. A path that leaves the folder — `..`, or a symlink pointing out — is refused.
    public static func read(_ relative: String, in folder: String, fileManager: FileManager = .default) throws -> String {
        let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        let target = URL(fileURLWithPath: (folder as NSString).appendingPathComponent(relative)).standardized
        guard fileManager.fileExists(atPath: target.path) else { throw ReadError.missing(list(in: folder, fileManager: fileManager)) }
        let real = target.resolvingSymlinksInPath().path
        guard real.hasPrefix(root + "/") else { throw ReadError.outside }
        let size = (try? fileManager.attributesOfItem(atPath: real)[.size] as? Int) ?? 0
        guard size <= maxFileBytes else { throw ReadError.tooLarge(size) }
        guard let data = fileManager.contents(atPath: real), let text = String(data: data, encoding: .utf8) else { throw ReadError.notText }
        return text
    }

    /// Value of one front-matter key, e.g. `allowed-tools`.
    public static func frontMatterValue(_ key: String, in markdown: String) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            if line.hasPrefix("\(key):") {
                let value = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
                return value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        return nil
    }

    /// Departures from the specification. Warnings, never a reason to hide a skill.
    public static func warnings(name: String, folderName: String?, description: String, body: String) -> [String] {
        var out: [String] = []
        let slug = name.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil
        if !name.isEmpty, !slug { out.append("name should be lowercase letters, digits and single hyphens") }
        if name.count > 64 { out.append("name is longer than 64 characters") }
        if let folderName, !name.isEmpty, name != folderName { out.append("name does not match the folder name") }
        if description.isEmpty { out.append("no description: the model cannot tell when to use it") }
        else if description.count > 1024 { out.append("description is longer than 1024 characters") }
        if body.components(separatedBy: "\n").count > 500 { out.append("SKILL.md is over 500 lines: move detail into references/") }
        return out
    }

    /// What `skill_load` appends so the model knows what else it can open.
    public static func footer(files: [String], skillName: String, allowedTools: String?) -> String {
        var out = ""
        if let allowedTools, !allowedTools.isEmpty {
            out += "\n\n[This skill expects these tools: \(allowedTools). Using them still needs the usual permissions.]"
        }
        if !files.isEmpty {
            out += "\n\n[Files in this skill; read one with skill_load name \"\(skillName)\" and file \"<path>\": \(files.joined(separator: ", "))]"
        }
        return out
    }
}
