/// MCP tool definitions for the display (names, descriptions, JSON Schemas).
///
/// The schemas are deliberately small: every token here is sent with each
/// request and every token the model writes into a tool call costs latency.
library;

import '../mcp/tool_annotations.dart';

/// One MCP tool exposed by the display.
class DisplayToolSpec {
  const DisplayToolSpec({
    required this.name,
    required this.description,
    required this.inputSchema,
    required this.annotations,
  });

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final McpToolAnnotations annotations;

  Map<String, dynamic> toJson() => {
    'name': name,
    'description': description,
    'inputSchema': inputSchema,
    'annotations': annotations.toJson(),
  };
}

const String _nodeTypesDoc =
    'Types: heading{text} | text{text; **bold** *italic*; - list} | '
    'cards{items:[{title,subtitle?,body?,image?,value?}],layout?:list|grid} | '
    'table{columns,rows:[[..]]} | stats{items:[{label,value,delta?,spark?}]} | '
    'metric{label,value,delta?,spark?:[n]} | kv{items:[[k,v]]} | chips|buttons{items:[str]} | '
    'progress{value 0-1,label?} | '
    'chart{kind?:bar|line,labels,values|series:[{name,values}],unit?} | '
    'steps{items:[{title,text?,time?,state?:done|now|todo|error}]} | '
    'checklist{items:[{text,done?}]} | callout{text,title?,tone?:info|ok|warn|error|quote,by?} | '
    'code{text,lang?} | image{url,caption?} | video{url,loop?} | divider | '
    'row|column|grid{children,cols?} | html{html,data?} | graph{nodes,edges,steps?}. '
    'Live: no scroll; `project`: scrolls.';

final Map<String, dynamic> _nodeSchema = {
  'type': 'object',
  'properties': {
    // The types are listed in show's description.
    'type': {'type': 'string'},
    'id': {'type': 'string'},
    'text': {'type': 'string'},
    // Gemini refuses an array without items: {} is any item.
    'items': {'type': 'array', 'items': {}},
    'columns': {
      'type': 'array',
      'items': {'type': 'string'},
    },
    'rows': {
      'type': 'array',
      'items': {'type': 'array', 'items': {}},
    },
    'url': {'type': 'string'},
    'caption': {'type': 'string'},
    'label': {'type': 'string'},
    'value': {},
    'layout': {'type': 'string'},
    'cols': {'type': 'integer'},
    'loop': {'type': 'boolean'},
    'html': {'type': 'string'},
    'data': {},
    'height': {'type': 'number'},
    'children': {
      'type': 'array',
      'items': {'type': 'object'},
    },
  },
  'required': ['type'],
};

final List<DisplayToolSpec> displayToolSpecs = [
  DisplayToolSpec(
    name: 'show',
    description:
        'Show a view (`project` saves on card: MUST end with `buttons` of next actions). '
        'body:[{type,id?,...}]. $_nodeTypesDoc Ordinals 1..N; taps->"[display] ...".',
    inputSchema: {
      'type': 'object',
      'properties': {
        'title': {'type': 'string'},
        'subtitle': {'type': 'string'},
        'body': {'type': 'array', 'items': _nodeSchema},
        'project': {'type': 'string'},
        'summary': {'type': 'string'},
      },
      'required': ['title', 'body'],
    },
    annotations: const McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    ),
  ),
  const DisplayToolSpec(
    name: 'update',
    description:
        'Patch the current view. id: a component\'s (show, get_state). set: props to replace, e.g. '
        '{"value":0.8}. append: items, rows or nodes. values: a form\'s {field: value}. remove: true '
        'deletes it.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'id': {'type': 'string'},
        'set': {'type': 'object'},
        'append': {'type': 'array', 'items': {}},
        'values': {'type': 'object'},
        'remove': {'type': 'boolean'},
      },
      'required': ['id'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    ),
  ),
  const DisplayToolSpec(
    name: 'form',
    description:
        'Show a form as a new view. Returns at once; on submit you get "[display] form ... '
        'submitted: {values}". date: YYYY-MM-DD; select: options (with ordinals); slider: min, '
        'max, step.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'title': {'type': 'string'},
        'id': {'type': 'string'},
        'intro': {'type': 'string'},
        'submit': {'type': 'string', 'description': 'Button label.'},
        'fields': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'name': {'type': 'string'},
              'label': {'type': 'string'},
              'type': {
                'type': 'string',
                'enum': [
                  'text',
                  'number',
                  'date',
                  'select',
                  'checkbox',
                  'slider',
                ],
              },
              'options': {
                'type': 'array',
                'items': {'type': 'string'},
              },
              'default': {},
              'required': {'type': 'boolean'},
              'min': {'type': 'number'},
              'max': {'type': 'number'},
              'step': {'type': 'number'},
              'placeholder': {'type': 'string'},
            },
            'required': ['name', 'type'],
          },
        },
      },
      'required': ['title', 'fields'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  ),
  const DisplayToolSpec(
    name: 'video',
    description:
        'Play a video file (mp4, mov, m3u8; https or file://; not YouTube or web pages) '
        'full-window. Without url: control the current one (control, seek in seconds).',
    inputSchema: {
      'type': 'object',
      'properties': {
        'url': {'type': 'string'},
        'title': {'type': 'string'},
        'loop': {'type': 'boolean'},
        'control': {
          'type': 'string',
          'enum': ['play', 'pause'],
        },
        'seek': {'type': 'number'},
      },
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    ),
  ),
  DisplayToolSpec(
    name: 'html',
    description:
        'Show a page you program (HTML, CSS, JS: canvas, SVG, games, 3D, charts...) when no show '
        'node fits. Scripts inline or from cdn.jsdelivr.net, unpkg.com, cdnjs.cloudflare.com, '
        'esm.sh; no iframes. Fills the view under the title (full: edge to edge; keep the top-right '
        'corner free for the orb). CSS vars: --bg --surface --border --accent --accent2 --text '
        '--muted --positive --negative, --s scale (font 22px*--s). JS: minerva.data; minerva.onData '
        '= fn(data) on update set:{data}; minerva.send(v) reaches you as "[page] ... sent:"; '
        'minerva.state(v) shows in get_state. Returns its JS errors on load: fix them. set:{html} '
        'reloads.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'title': {'type': 'string'},
        'html': {'type': 'string', 'description': 'Body fragment or whole document.'},
        'data': {},
        'full': {'type': 'boolean'},
        'id': {'type': 'string', 'description': 'Default page1.'},
      },
      'required': ['html'],
    },
    annotations: const McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    ),
  ),
  DisplayToolSpec(
    name: 'graph',
    description:
        'Show a diagram as a new view: nodes and edges laid out for you, fitted to the view (or '
        'a show node {type:"graph",...}). layout: layered (DAG, default; dir TB|LR|BT|RL), tree, '
        'force. Node: "id" or {id, label?, sub?, kind? (a color each, legend), color?, shape? '
        'box|pill|circle|diamond|tri, ports?:[id|{id,label?,side?}], hl?}. Edge: [from,to,label?] '
        'or {from, to ("node:port" ends at a port), label?, arrow? to|from|both|none, dash?, hl?}; '
        'directed:false: no arrows. hl dims the rest. steps: [{caption, nodes?, edges? (omitted: '
        'as before), hl?:[ids]}], animated, with prev/next; step: the one shown. Taps come as '
        '"[display] tapped node ...". update set:{steps|step|nodes|edges} changes it in place. '
        'Use it, not html, for graphs, trees, flows, state machines, algorithm steps.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'title': {'type': 'string'},
        'id': {'type': 'string'},
        'layout': {
          'type': 'string',
          'enum': ['layered', 'tree', 'force'],
        },
        'dir': {
          'type': 'string',
          'enum': ['TB', 'LR', 'BT', 'RL'],
        },
        'directed': {'type': 'boolean'},
        'nodes': {'type': 'array', 'items': {}},
        'edges': {'type': 'array', 'items': {}},
        'steps': {'type': 'array', 'items': {}},
        'step': {'type': 'integer'},
        'caption': {'type': 'string'},
      },
      'required': ['title'],
    },
    annotations: const McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  ),
  const DisplayToolSpec(
    name: 'clear',
    description: 'Clear the display (back to the idle animation).',
    inputSchema: {'type': 'object', 'properties': {}},
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  ),
  const DisplayToolSpec(
    name: 'get_state',
    description:
        'What is on screen: component ids, ordinals [n], form values and recent user actions.',
    inputSchema: {'type': 'object', 'properties': {}},
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  ),
];
