import Foundation

/// The computer control tools.
///
/// Deliberately not part of `ToolSchemaCatalog`: an agent with an empty tool list gets every
/// catalog tool, and the mouse and keyboard must never arrive that way. They are added to a
/// request only for an agent whose own "Computer control" switch is on.
public enum ComputerToolCatalog {
    public static let screenshot = "computer_screenshot"
    /// The tools that move the mouse or press keys. Each call needs the person's approval.
    public static let actionNames: Set<String> = ["computer_click", "computer_type", "computer_key", "computer_scroll"]

    public static var tools: [Tool] {
        let point = #""x":{"type":"number","description":"Screenshot pixels from the left."},"y":{"type":"number","description":"Screenshot pixels from the top."}"#
        func tool(_ name: String, _ title: String, _ description: String, _ schema: String) -> Tool {
            Tool(id: name, name: name, displayName: title, description: description, category: .system,
                 parametersJsonSchema: schema, requiresApproval: actionNames.contains(name))
        }
        return [
            tool(screenshot, "Screenshot Screen",
                 "See the main display, menus and pop-ups included (this app's own windows are left out). Pass x, y, width and height to enlarge a region; click coordinates are still those of the full screenshot.",
                 "{\"type\":\"object\",\"properties\":{\(point),\"width\":{\"type\":\"number\"},\"height\":{\"type\":\"number\"}}}"),
            tool("computer_click", "Click or Drag",
                 "Click at a point of the last screenshot, or drag from it to to_x/to_y. Returns a new screenshot, so do not take one separately.",
                 "{\"type\":\"object\",\"properties\":{\(point),\"button\":{\"type\":\"string\",\"enum\":[\"left\",\"right\"]},\"double\":{\"type\":\"boolean\"},\"to_x\":{\"type\":\"number\"},\"to_y\":{\"type\":\"number\"}},\"required\":[\"x\",\"y\"]}"),
            tool("computer_type", "Type Text",
                 "Type text into whatever has keyboard focus in the app in front. Returns a new screenshot.",
                 #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#),
            tool("computer_key", "Press Key",
                 "Press a key or shortcut, e.g. return, tab, cmd+s. Quit, close, log out, lock screen and Force Quit shortcuts are refused. Returns a new screenshot.",
                 #"{"type":"object","properties":{"key":{"type":"string"}},"required":["key"]}"#),
            tool("computer_scroll", "Scroll",
                 "Scroll at a point of the last screenshot. Positive amount scrolls down, negative up (pixels). Returns a new screenshot.",
                 "{\"type\":\"object\",\"properties\":{\(point),\"amount\":{\"type\":\"number\"}},\"required\":[\"x\",\"y\",\"amount\"]}"),
        ]
    }
}
