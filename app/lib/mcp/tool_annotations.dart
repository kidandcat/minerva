/// Behavior hints attached to an MCP tool definition (`ToolAnnotations` in the MCP spec).
///
/// All four boolean fields are required explicitly so no tool relies on implicit defaults and
/// MCP clients / directories always receive four explicit booleans in `tools/list`.
class McpToolAnnotations {
  const McpToolAnnotations({
    required this.readOnlyHint,
    required this.destructiveHint,
    required this.idempotentHint,
    required this.openWorldHint,
  });

  final bool readOnlyHint;
  final bool destructiveHint;
  final bool idempotentHint;
  final bool openWorldHint;

  Map<String, dynamic> toJson() => {
        'readOnlyHint': readOnlyHint,
        'destructiveHint': destructiveHint,
        'idempotentHint': idempotentHint,
        'openWorldHint': openWorldHint,
      };
}
