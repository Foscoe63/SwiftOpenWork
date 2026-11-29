import Foundation
import AppKit
import SwiftUI
import Combine
import SwiftOpenWorkCore
import SwiftOpenWorkStorage
import SwiftOpenWorkLocalInference
import SwiftOpenWorkEngine

@MainActor
extension AppState {
    // MARK: - Agents
    public func saveAgent(_ agent: Agent) {
        if let idx = agents.firstIndex(where: { $0.id == agent.id }) {
            agents[idx] = agent
        } else {
            agents.append(agent)
        }
        persistence.saveAgents(agents)
    }

    /// Loads a saved role-tools template: sets each listed agent's allowlist and enables the
    /// MCP servers it names. Returns true when anything changed.
    @discardableResult
    public func applyToolTemplate(_ template: AgentToolTemplate) -> Bool {
        var servers = settings.mcpServers
        guard template.apply(to: &agents, servers: &servers) else { return false }
        persistence.saveAgents(agents)
        if servers != settings.mcpServers { settings.mcpServers = servers }
        return true
    }

    public func deleteAgent(_ agent: Agent) {
        agents.removeAll(where: { $0.id == agent.id })
        persistence.saveAgents(agents)
        forgetAgentInTeamMap(agent.id)
    }

    // MARK: - Skills
    public func saveSkill(_ skill: Skill) {
        if let idx = skills.firstIndex(where: { $0.id == skill.id }) {
            skills[idx] = skill
        } else {
            skills.append(skill)
        }
        persistence.saveSkills(skills)
        showToast("Skill '\(skill.name)' saved")
    }

    public func deleteSkill(_ skill: Skill) {
        skills.removeAll(where: { $0.id == skill.id })
        persistence.saveSkills(skills)
        showToast("Skill deleted")
    }

    public func importSkillFromFile(url: URL) {
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let name = url.deletingPathExtension().lastPathComponent
            let skill = Skill(
                name: name.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized,
                description: "Imported from \(url.lastPathComponent)",
                category: "Imported",
                content: content,
                source: .fileImport,
                filePath: url.path
            )
            saveSkill(skill)
            showToast("Imported skill: \(skill.name)")
        } catch {
            showToast("Failed to read skill file: \(error.localizedDescription)")
        }
    }

    public func importSkillsFromFolder(url: URL) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: nil) else { return }
        var importedCount = 0
        for case let fileUrl as URL in enumerator {
            if fileUrl.lastPathComponent.lowercased() == "skill.md" || fileUrl.pathExtension.lowercased() == "md" {
                if let content = try? String(contentsOf: fileUrl, encoding: .utf8), content.contains("#") {
                    let parentFolder = fileUrl.deletingLastPathComponent().lastPathComponent
                    let skillName = parentFolder.isEmpty ? fileUrl.deletingPathExtension().lastPathComponent : parentFolder
                    let skill = Skill(
                        name: skillName.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized,
                        description: "Imported from \(fileUrl.path)",
                        category: "Folder Import",
                        content: content,
                        source: .fileImport,
                        filePath: fileUrl.path
                    )
                    saveSkill(skill)
                    importedCount += 1
                }
            }
        }
        showToast("Imported \(importedCount) skills from directory")
    }

    public func importSkillFromUrl(urlString: String, name: String? = nil) {
        guard let url = URL(string: urlString) else {
            showToast("Invalid URL")
            return
        }
        Task { [weak self] in
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let content = String(data: data, encoding: .utf8) else {
                    await MainActor.run { self?.showToast("Failed to fetch skill from URL") }
                    return
                }
                let skillName = name?.isEmpty == false ? name! : url.lastPathComponent.replacingOccurrences(of: ".md", with: "").capitalized
                let skill = Skill(
                    name: skillName,
                    description: "Imported from \(urlString)",
                    category: "Web Import",
                    content: content,
                    source: .urlImport,
                    url: urlString
                )
                await MainActor.run {
                    self?.saveSkill(skill)
                    self?.showToast("Imported skill: \(skill.name)")
                }
            } catch {
                await MainActor.run {
                    self?.showToast("Fetch error: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Extensions & Plugins
    public func savePlugin(_ plugin: AppExtensionPlugin) {
        if let idx = plugins.firstIndex(where: { $0.id == plugin.id }) {
            plugins[idx] = plugin
        } else {
            plugins.append(plugin)
        }
        persistence.savePlugins(plugins)
        showToast("Plugin '\(plugin.name)' saved")
    }

    public func deletePlugin(_ plugin: AppExtensionPlugin) {
        plugins.removeAll(where: { $0.id == plugin.id })
        persistence.savePlugins(plugins)
        showToast("Deleted plugin '\(plugin.name)'")
    }

    public func importPluginFromFile(url: URL) {
        do {
            let data = try Data(contentsOf: url)
            if let decoded = try? JSONDecoder().decode(AppExtensionPlugin.self, from: data) {
                savePlugin(decoded)
                showToast("Imported plugin: \(decoded.name)")
            } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let name = (json["name"] as? String) ?? url.deletingPathExtension().lastPathComponent
                let desc = (json["description"] as? String) ?? "Imported from \(url.lastPathComponent)"
                let command = (json["command"] as? String) ?? ""
                let plugin = AppExtensionPlugin(
                    name: name,
                    description: desc,
                    pluginType: .customScript,
                    source: .file,
                    pathOrUrl: url.path,
                    command: command
                )
                savePlugin(plugin)
                showToast("Imported plugin config: \(plugin.name)")
            } else {
                let _ = String(data: data, encoding: .utf8) ?? ""
                let plugin = AppExtensionPlugin(
                    name: url.deletingPathExtension().lastPathComponent.capitalized,
                    description: "Script plugin loaded from \(url.lastPathComponent)",
                    pluginType: .customScript,
                    source: .file,
                    pathOrUrl: url.path,
                    command: url.path
                )
                savePlugin(plugin)
                showToast("Imported script plugin: \(plugin.name)")
            }
        } catch {
            showToast("Failed to read plugin: \(error.localizedDescription)")
        }
    }

    public func importPluginFromUrl(urlString: String, name: String? = nil) {
        guard let url = URL(string: urlString) else {
            showToast("Invalid URL")
            return
        }
        Task { [weak self] in
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    await MainActor.run { self?.showToast("Failed to fetch from URL") }
                    return
                }
                let pluginName = name?.isEmpty == false ? name! : url.lastPathComponent.replacingOccurrences(of: ".json", with: "").capitalized
                if let decoded = try? JSONDecoder().decode(AppExtensionPlugin.self, from: data) {
                    await MainActor.run {
                        self?.savePlugin(decoded)
                        self?.showToast("Imported plugin: \(decoded.name)")
                    }
                } else {
                    let plugin = AppExtensionPlugin(
                        name: pluginName,
                        description: "Remote plugin loaded from \(urlString)",
                        pluginType: .mcpServer,
                        source: .gitUrl,
                        pathOrUrl: urlString
                    )
                    await MainActor.run {
                        self?.savePlugin(plugin)
                        self?.showToast("Imported plugin: \(plugin.name)")
                    }
                }
            } catch {
                await MainActor.run {
                    self?.showToast("Plugin fetch error: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - MCP Servers
    public func saveMcpServer(_ config: MCPServerConfig) {
        if let idx = settings.mcpServers.firstIndex(where: { $0.id == config.id }) {
            settings.mcpServers[idx] = config
        } else {
            settings.mcpServers.append(config)
        }
        updateSettings(settings)
        syncMcpTools()
        showToast("MCP Server '\(config.name)' saved")
    }

    public func deleteMcpServer(_ config: MCPServerConfig) {
        let toolId = "mcp_\(config.id)"
        let clean = config.name.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
        let toolName = "\(clean)_call"

        settings.mcpServers.removeAll(where: { $0.id == config.id })
        updateSettings(settings)

        tools.removeAll(where: { $0.id == toolId || $0.name == toolName })
        persistence.saveTools(tools)

        showToast("MCP Server deleted")
    }

    public func syncMcpTools() {
        var currentTools = persistence.loadTools()

        for server in settings.mcpServers {
            let toolId = "mcp_\(server.id)"
            let clean = server.name.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
            let toolName = "\(clean)_call"

            if let idx = currentTools.firstIndex(where: { $0.id == toolId || $0.name == toolName }) {
                currentTools[idx].displayName = "\(server.name) MCP Server"
                currentTools[idx].description = "Executes tools and actions via the \(server.name) MCP server (\(server.transportType.displayName))"
                currentTools[idx].category = .mcp
                currentTools[idx].isEnabled = server.isEnabled
            } else {
                currentTools.append(Tool(
                    id: toolId,
                    name: toolName,
                    displayName: "\(server.name) MCP Server",
                    description: "Executes tools and actions via the \(server.name) MCP server (\(server.transportType.displayName))",
                    category: .mcp,
                    isEnabled: server.isEnabled
                ))
            }
        }

        // Remove tools for MCP servers that no longer exist
        currentTools.removeAll { tool in
            if tool.category == .mcp && tool.id.hasPrefix("mcp_") && tool.id != "mcp_universal_call" {
                let serverId = String(tool.id.dropFirst(4))
                return !settings.mcpServers.contains(where: { $0.id == serverId })
            }
            return false
        }

        self.tools = currentTools
        persistence.saveTools(currentTools)
    }
}
