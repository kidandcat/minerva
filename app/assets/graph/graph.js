// The graph node's page: lays out minerva.data (normalized in graph_model.dart) with
// dagre (layered), d3-hierarchy (tree) or d3-force (force), draws it as SVG fitted to the page,
// and animates between its steps. Node taps go out through minerva.send, the step through
// minerva.state.
(function () {
  'use strict';
  var NS = 'http://www.w3.org/2000/svg';
  var S = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--s')) || 1;
  var FAMILY = getComputedStyle(document.body).fontFamily;
  var FS = { label: 18 * S, sub: 13.5 * S, port: 11 * S, edge: 13.5 * S };
  var PAD_X = 16 * S, PAD_Y = 10 * S;
  var DURATION = 650, SAMPLES = 32, MAX_ZOOM = 1.6;
  var NAMED = {
    accent: 'var(--accent)', accent2: 'var(--accent2)', positive: 'var(--positive)', negative: 'var(--negative)',
    muted: 'var(--muted)', text: 'var(--text)', green: 'var(--positive)', red: 'var(--negative)',
    violet: 'var(--accent)', purple: 'var(--accent)', pink: 'var(--accent2)', magenta: 'var(--accent2)',
    blue: '#60a5fa', sky: '#38bdf8', amber: '#fbbf24', yellow: '#facc15', orange: '#fb923c', teal: '#2dd4bf',
    cyan: '#22d3ee', gray: 'var(--muted)', grey: 'var(--muted)'
  };
  // Colors of kinds without one of their own, in order of appearance.
  var PALETTE = ['var(--accent)', '#38bdf8', 'var(--positive)', '#fbbf24', '#fb923c', '#2dd4bf', 'var(--negative)', '#f472b6'];

  // ---------------------------------------------------------------------------------------------
  // DOM.

  function el(tag, attrs, parent) {
    var e = document.createElementNS(NS, tag);
    for (var k in attrs) e.setAttribute(k, attrs[k]);
    if (parent) parent.appendChild(e);
    return e;
  }
  function div(id, parent) {
    var d = document.createElement('div');
    if (id) d.id = id;
    parent.appendChild(d);
    return d;
  }
  var host = document.getElementById('graph');
  var stage = div('stage', host);
  var svg = el('svg', {}, stage);
  var defs = el('defs', {}, svg);
  var glow = el('filter', { id: 'glow', x: '-50%', y: '-50%', width: '200%', height: '200%' }, defs);
  var shadow = el('feDropShadow', { dx: 0, dy: 0, stdDeviation: 5 * S }, glow);
  shadow.style.floodColor = 'var(--accent2)';
  shadow.style.floodOpacity = '0.75';
  function marker(id, color) {
    var m = el('marker', {
      id: id, viewBox: '0 0 10 10', refX: 9, refY: 5, markerUnits: 'userSpaceOnUse',
      markerWidth: 13 * S, markerHeight: 13 * S, orient: 'auto-start-reverse'
    }, defs);
    el('path', { d: 'M0,1 L10,5 L0,9 z' }, m).style.fill = color;
  }
  marker('arrow', 'color-mix(in srgb, var(--muted) 85%, transparent)');
  marker('arrow-hl', 'var(--accent2)');
  var view = el('g', {}, svg);
  var gEdges = el('g', {}, view), gLabels = el('g', {}, view), gNodes = el('g', {}, view);
  var legend = div('legend', stage);
  var bar = div('bar', host);
  function button(id, d) {
    var b = document.createElement('button');
    b.id = id;
    b.innerHTML = '<svg viewBox="0 0 24 24"><path d="' + d + '"/></svg>';
    bar.appendChild(b);
    return b;
  }
  var prev = button('prev', 'M15 5 L8 12 L15 19');
  var caption = div('caption', bar);
  var count = document.createElement('span');
  count.id = 'count';
  bar.appendChild(count);
  var next = button('next', 'M9 5 L16 12 L9 19');
  var empty = div('empty', stage);

  var ctx = document.createElement('canvas').getContext('2d');
  function textWidth(text, size, weight) {
    ctx.font = (weight || 400) + ' ' + size + 'px ' + FAMILY;
    return ctx.measureText(text).width;
  }

  // ---------------------------------------------------------------------------------------------
  // Geometry.

  function hasPortLabels(n) {
    return (n.ports || []).some(function (p) { return p.label; });
  }

  function nodeSize(n) {
    var lines = String(n.label == null ? n.id : n.label).split('\n');
    var tw = 0;
    lines.forEach(function (l) { tw = Math.max(tw, textWidth(l, FS.label, 600)); });
    if (n.sub) tw = Math.max(tw, textWidth(n.sub, FS.sub));
    var th = lines.length * FS.label * 1.25 + (n.sub ? FS.sub * 1.35 : 0);
    var w = tw + 2 * PAD_X, h = th + 2 * PAD_Y;
    if (hasPortLabels(n)) h += 2 * FS.port * 1.2;
    var ports = (n.ports || []).length;
    w = Math.max(w, 64 * S, (ports + 1) * 20 * S);
    switch (n.shape) {
      case 'circle': w = h = Math.max(w, h) * 1.05; break;
      case 'diamond': w *= 1.45; h *= 1.6; break;
      case 'tri': w = Math.max(w * 1.6, h * 1.5); h *= 1.75; break;
    }
    return { w: w, h: h, th: th, lines: lines };
  }

  // Vertices of polygon shapes, relative to the center.
  function polygon(shape, w, h) {
    if (shape === 'diamond') return [[0, -h / 2], [w / 2, 0], [0, h / 2], [-w / 2, 0]];
    if (shape === 'tri') return [[0, -h / 2], [w / 2, h / 2], [-w / 2, h / 2]];
    return null;
  }

  // Where the ray from the center of a node toward (dx, dy) leaves its shape.
  function border(shape, w, h, dx, dy) {
    if (!dx && !dy) dy = -1;
    if (shape === 'circle') {
      var len = Math.hypot(dx, dy);
      return [dx / len * w / 2, dy / len * w / 2];
    }
    var poly = polygon(shape, w, h);
    if (!poly) {
      var t = Math.min(dx ? (w / 2) / Math.abs(dx) : Infinity, dy ? (h / 2) / Math.abs(dy) : Infinity);
      return [dx * t, dy * t];
    }
    var best = Infinity;
    for (var i = 0; i < poly.length; i++) {
      var a = poly[i], b = poly[(i + 1) % poly.length];
      var ex = b[0] - a[0], ey = b[1] - a[1];
      var den = dx * ey - dy * ex;
      if (Math.abs(den) < 1e-9) continue;
      var s = (a[0] * ey - a[1] * ex) / den;
      var u = (a[0] * dy - a[1] * dx) / den;
      if (s > 0 && u >= -1e-6 && u <= 1 + 1e-6) best = Math.min(best, s);
    }
    if (best === Infinity) best = 0;
    return [dx * best, dy * best];
  }

  function shapePath(shape, w, h) {
    var poly = polygon(shape, w, h);
    if (poly) {
      return 'M' + poly.map(function (p) { return p[0].toFixed(1) + ',' + p[1].toFixed(1); }).join('L') + 'Z';
    }
    if (shape === 'circle') {
      var r = w / 2;
      return 'M' + (-r) + ',0A' + r + ',' + r + ' 0 1,0 ' + r + ',0A' + r + ',' + r + ' 0 1,0 ' + (-r) + ',0Z';
    }
    var rr = shape === 'pill' ? h / 2 : Math.min(10 * S, h / 3);
    var x = -w / 2, y = -h / 2;
    return 'M' + (x + rr) + ',' + y + 'H' + (x + w - rr) + 'A' + rr + ',' + rr + ' 0 0 1 ' + (x + w) + ',' + (y + rr) +
      'V' + (y + h - rr) + 'A' + rr + ',' + rr + ' 0 0 1 ' + (x + w - rr) + ',' + (y + h) + 'H' + (x + rr) +
      'A' + rr + ',' + rr + ' 0 0 1 ' + x + ',' + (y + h - rr) + 'V' + (y + rr) + 'A' + rr + ',' + rr + ' 0 0 1 ' +
      (x + rr) + ',' + y + 'Z';
  }

  // A smooth curve through pts (Catmull-Rom), resampled to SAMPLES points evenly along it.
  function sample(pts) {
    var dense = [pts[0]];
    for (var i = 0; i < pts.length - 1; i++) {
      var p0 = pts[i - 1] || pts[i], p1 = pts[i], p2 = pts[i + 1], p3 = pts[i + 2] || pts[i + 1];
      var b1 = [p1[0] + (p2[0] - p0[0]) / 6, p1[1] + (p2[1] - p0[1]) / 6];
      var b2 = [p2[0] - (p3[0] - p1[0]) / 6, p2[1] - (p3[1] - p1[1]) / 6];
      var steps = 12;
      for (var k = 1; k <= steps; k++) {
        var t = k / steps, u = 1 - t;
        dense.push([
          u * u * u * p1[0] + 3 * u * u * t * b1[0] + 3 * u * t * t * b2[0] + t * t * t * p2[0],
          u * u * u * p1[1] + 3 * u * u * t * b1[1] + 3 * u * t * t * b2[1] + t * t * t * p2[1]
        ]);
      }
    }
    var acc = [0];
    for (var j = 1; j < dense.length; j++) {
      acc.push(acc[j - 1] + Math.hypot(dense[j][0] - dense[j - 1][0], dense[j][1] - dense[j - 1][1]));
    }
    var total = acc[acc.length - 1], out = [], seg = 0;
    for (var n = 0; n < SAMPLES; n++) {
      var at = total * n / (SAMPLES - 1);
      while (seg < dense.length - 2 && acc[seg + 1] < at) seg++;
      var span = acc[seg + 1] - acc[seg] || 1, f = Math.min(1, Math.max(0, (at - acc[seg]) / span));
      out.push([
        dense[seg][0] + (dense[seg + 1][0] - dense[seg][0]) * f,
        dense[seg][1] + (dense[seg + 1][1] - dense[seg][1]) * f
      ]);
    }
    return out;
  }

  // ---------------------------------------------------------------------------------------------
  // Layouts: each sets x, y on the frame's nodes and returns the inner route points of each edge
  // (by key) when the layout routes them (dagre).

  function horizontal(dir) { return dir === 'LR' || dir === 'RL'; }

  function layered(f, dir) {
    var g = new dagre.graphlib.Graph({ multigraph: true });
    var wide = horizontal(dir);
    g.setGraph({ rankdir: dir, nodesep: (wide ? 30 : 44) * S, ranksep: (wide ? 70 : 60) * S, edgesep: 18 * S, marginx: 0, marginy: 0 });
    g.setDefaultEdgeLabel(function () { return {}; });
    f.nodes.forEach(function (n) { g.setNode(n.id, { width: n.w, height: n.h }); });
    f.edges.forEach(function (e) {
      g.setEdge(e.from, e.to, { width: e.lw || 0, height: e.lh || 0, labelpos: 'c', minlen: 1 }, e.key);
    });
    dagre.layout(g);
    f.nodes.forEach(function (n) { var d = g.node(n.id); n.x = d.x; n.y = d.y; });
    var routes = {};
    f.edges.forEach(function (e) {
      var d = g.edge({ v: e.from, w: e.to, name: e.key });
      if (d && d.points && d.points.length > 2) {
        routes[e.key] = d.points.slice(1, -1).map(function (p) { return [p.x, p.y]; });
      }
    });
    return routes;
  }

  function isForest(f) {
    var parent = {};
    for (var i = 0; i < f.edges.length; i++) {
      var e = f.edges[i];
      if (e.from === e.to || parent[e.to] !== undefined) return false;
      parent[e.to] = e.from;
    }
    // No cycles: every chain of parents ends.
    for (var id in parent) {
      var seen = {}, at = id;
      while (parent[at] !== undefined) {
        if (seen[at]) return false;
        seen[at] = true;
        at = parent[at];
      }
    }
    return true;
  }

  function tree(f, dir) {
    if (!isForest(f)) return layered(f, dir);
    var wide = horizontal(dir);
    var byId = {}, kids = { '\u0000root': [] }, hasParent = {};
    f.nodes.forEach(function (n) { byId[n.id] = n; kids[n.id] = []; });
    f.edges.forEach(function (e) { kids[e.from].push(e.to); hasParent[e.to] = true; });
    f.nodes.forEach(function (n) { if (!hasParent[n.id]) kids['\u0000root'].push(n.id); });
    var root = d3.hierarchy('\u0000root', function (id) { return kids[id]; });
    function cross(d) { var n = byId[d.data]; return n ? (wide ? n.h : n.w) : 0; }
    d3.tree().nodeSize([1, 1]).separation(function (a, b) {
      return (cross(a) + cross(b)) / 2 + (a.parent === b.parent ? 26 : 46) * S;
    })(root);
    // Each depth as deep as its deepest node.
    var depthSize = [];
    root.each(function (d) {
      var n = byId[d.data];
      if (n) depthSize[d.depth] = Math.max(depthSize[d.depth] || 0, wide ? n.w : n.h);
    });
    var offset = [0, 0];
    for (var k = 1; k < depthSize.length; k++) {
      offset[k] = (k === 1 ? 0 : offset[k - 1] + depthSize[k - 1] / 2 + (wide ? 70 : 60) * S) + (k === 1 ? 0 : depthSize[k] / 2);
    }
    var flip = dir === 'BT' || dir === 'RL' ? -1 : 1;
    root.each(function (d) {
      var n = byId[d.data];
      if (!n) return;
      var main = flip * offset[d.depth];
      if (wide) { n.x = main; n.y = d.x; } else { n.x = d.x; n.y = main; }
    });
    return {};
  }

  function force(f, before) {
    var known = {};
    f.nodes.forEach(function (n) {
      var b = before && before[n.id];
      if (b) { n.x = b.x; n.y = b.y; known[n.id] = true; }
    });
    // New nodes start next to a neighbor that was already there.
    f.nodes.forEach(function (n, i) {
      if (known[n.id]) return;
      var e = f.edges.find(function (e) {
        return (e.from === n.id && known[e.to]) || (e.to === n.id && known[e.from]);
      });
      if (e) {
        var o = f.byId[e.from === n.id ? e.to : e.from];
        n.x = o.x + 40 * S * Math.cos(i * 2.4);
        n.y = o.y + 40 * S * Math.sin(i * 2.4);
      }
    });
    var links = [], pairs = {};
    f.edges.forEach(function (e) {
      if (e.from === e.to) return;
      var k = e.from < e.to ? e.from + '\u0000' + e.to : e.to + '\u0000' + e.from;
      if (pairs[k]) return;
      pairs[k] = true;
      links.push({ source: e.from, target: e.to });
    });
    function radius(n) { return Math.hypot(n.w, n.h) / 2; }
    var sim = d3.forceSimulation(f.nodes)
      .force('link', d3.forceLink(links).id(function (n) { return n.id; })
        .distance(function (l) { return radius(l.source) + radius(l.target) + 40 * S; }).strength(0.6))
      .force('charge', d3.forceManyBody().strength(-900 * S))
      .force('collide', d3.forceCollide(function (n) { return radius(n) + 10 * S; }).strength(0.9))
      .force('x', d3.forceX(0).strength(0.05))
      .force('y', d3.forceY(0).strength(0.05))
      .stop();
    if (Object.keys(known).length === f.nodes.length && f.nodes.length) sim.alpha(0.3);
    for (var i = 0; i < 300; i++) sim.tick();
    f.nodes.forEach(function (n) { delete n.vx; delete n.vy; delete n.index; });
    return {};
  }

  // ---------------------------------------------------------------------------------------------
  // A frame's target: every node and edge with its final geometry.

  var kindColors = {};

  function colorOf(n) {
    var c = n.color && (NAMED[String(n.color).toLowerCase()] || (CSS.supports('color', n.color) ? n.color : null));
    if (c) return c;
    if (n.kind) return kindColors[n.kind];
    return null;
  }

  function prepare(data) {
    kindColors = {};
    var next = 0;
    (data.frames || []).forEach(function (f) {
      (f.nodes || []).forEach(function (n) {
        if (!n.kind || kindColors[n.kind]) return;
        var own = n.color && (NAMED[String(n.color).toLowerCase()] || (CSS.supports('color', n.color) ? n.color : null));
        kindColors[n.kind] = own || PALETTE[next++ % PALETTE.length];
      });
    });
  }

  function build(raw, data, before) {
    var dir = data.dir || 'TB';
    var f = { caption: raw.caption || '', nodes: [], edges: [], byId: {} };
    var hl = {};
    (raw.hl || []).forEach(function (id) { hl[id] = true; });
    (raw.nodes || []).forEach(function (r) {
      if (f.byId[r.id]) return;
      var n = Object.assign({}, r);
      var size = nodeSize(n);
      n.w = size.w; n.h = size.h; n.th = size.th; n.lines = size.lines;
      n.hl = !!(r.hl || hl[r.id]);
      n.fill = colorOf(n);
      n.ports = (r.ports || []).map(function (p) { return Object.assign({}, p); });
      n.portById = {};
      n.ports.forEach(function (p) { n.portById[p.id] = p; });
      f.nodes.push(n);
      f.byId[n.id] = n;
    });
    var seen = {};
    (raw.edges || []).forEach(function (r) {
      if (!f.byId[r.from] || !f.byId[r.to]) return;
      var e = Object.assign({}, r);
      var base = r.id || (r.from + (r.fp ? ':' + r.fp : '') + '>' + r.to + (r.tp ? ':' + r.tp : ''));
      seen[base] = (seen[base] || 0) + 1;
      e.key = seen[base] > 1 ? base + '#' + seen[base] : base;
      e.hl = !!(r.hl || (r.id && hl[r.id]));
      if (e.label) {
        e.lw = textWidth(e.label, FS.edge, e.hl ? 600 : 400) + 12 * S;
        e.lh = FS.edge * 1.5;
      }
      var arrow = r.arrow || (data.directed === false ? 'none' : 'to');
      e.end = arrow === 'to' || arrow === 'both';
      e.start = arrow === 'from' || arrow === 'both';
      if (e.fp && !f.byId[e.from].portById[e.fp]) e.fp = null;
      if (e.tp && !f.byId[e.to].portById[e.tp]) e.tp = null;
      f.edges.push(e);
    });
    f.dim = f.nodes.some(function (n) { return n.hl; }) || f.edges.some(function (e) { return e.hl; });
    var routes = !f.nodes.length ? {}
      : data.layout === 'force' ? force(f, before)
      : data.layout === 'tree' ? tree(f, dir)
      : layered(f, dir);
    placePorts(f, dir);
    routeEdges(f, routes);
    return f;
  }

  function placePorts(f, dir) {
    var wide = horizontal(dir);
    f.nodes.forEach(function (n) {
      if (!n.ports.length) return;
      // Where each port's wire goes: toward the node at its other end.
      n.ports.forEach(function (p, i) {
        var e = f.edges.find(function (e) {
          return (e.from === n.id && e.fp === p.id) || (e.to === n.id && e.tp === p.id);
        });
        var o = e && f.byId[e.from === n.id && e.fp === p.id ? e.to : e.from];
        if (o && o !== n) { p.toward = [o.x - n.x, o.y - n.y]; }
        var side = p.side;
        if (!side && p.toward) {
          var dx = p.toward[0] / n.w, dy = p.toward[1] / n.h;
          side = Math.abs(dx) > Math.abs(dy) ? (dx > 0 ? 'right' : 'left') : (dy > 0 ? 'bottom' : 'top');
        }
        if (!side) side = i === 0 ? (wide ? 'left' : 'top') : (wide ? 'right' : 'bottom');
        p.at = side;
      });
      ['top', 'bottom', 'left', 'right'].forEach(function (side) {
        var list = n.ports.filter(function (p) { return p.at === side; });
        var along = side === 'top' || side === 'bottom' ? 0 : 1;
        list.sort(function (a, b) {
          return (a.toward ? a.toward[along] : 0) - (b.toward ? b.toward[along] : 0);
        });
        list.forEach(function (p, i) {
          var frac = (i + 1) / (list.length + 1) - 0.5;
          var q = side === 'top' ? [frac * n.w, -n.h / 2] : side === 'bottom' ? [frac * n.w, n.h / 2]
            : side === 'left' ? [-n.w / 2, frac * n.h] : [n.w / 2, frac * n.h];
          var b = border(n.shape, n.w, n.h, q[0], q[1]);
          p.dx = b[0]; p.dy = b[1];
          p.nx = side === 'left' ? -1 : side === 'right' ? 1 : 0;
          p.ny = side === 'top' ? -1 : side === 'bottom' ? 1 : 0;
        });
      });
    });
  }

  function routeEdges(f, routes) {
    var groups = {};
    f.edges.forEach(function (e) {
      var k = e.from < e.to ? e.from + '\u0000' + e.to : e.to + '\u0000' + e.from;
      (groups[k] = groups[k] || []).push(e);
    });
    f.edges.forEach(function (e) {
      var a = f.byId[e.from], b = f.byId[e.to];
      var inner = routes[e.key] || [];
      var pts;
      if (a === b && !inner.length && !e.fp && !e.tp) {
        var x = a.x + a.w / 2, y = a.y, r = 30 * S;
        pts = [[x - 4 * S, y - a.h * 0.25], [x + r, y - a.h * 0.25 - r * 0.6], [x + r * 1.3, y], [x + r, y + a.h * 0.25 + r * 0.6], [x - 4 * S, y + a.h * 0.25]];
        pts[0] = addv([a.x, a.y], border(a.shape, a.w, a.h, pts[0][0] - a.x, pts[0][1] - a.y));
        pts[4] = addv([a.x, a.y], border(a.shape, a.w, a.h, pts[4][0] - a.x, pts[4][1] - a.y));
      } else {
        var reach = 30 * S;
        var head = [], tail = [];
        var pa = e.fp && a.portById[e.fp], pb = e.tp && b.portById[e.tp];
        var firstAim = inner[0] || (pb ? [b.x + pb.dx, b.y + pb.dy] : [b.x, b.y]);
        var lastAim = inner[inner.length - 1] || (pa ? [a.x + pa.dx, a.y + pa.dy] : [a.x, a.y]);
        if (pa) {
          var s = [a.x + pa.dx, a.y + pa.dy];
          head = [s, [s[0] + pa.nx * reach, s[1] + pa.ny * reach]];
        } else {
          head = [addv([a.x, a.y], border(a.shape, a.w, a.h, firstAim[0] - a.x, firstAim[1] - a.y))];
        }
        if (pb) {
          var t = [b.x + pb.dx, b.y + pb.dy];
          tail = [[t[0] + pb.nx * reach, t[1] + pb.ny * reach], t];
        } else {
          tail = [addv([b.x, b.y], border(b.shape, b.w, b.h, lastAim[0] - b.x, lastAim[1] - b.y))];
        }
        // Parallel wires between the same two nodes bow apart.
        var group = groups[e.from < e.to ? e.from + '\u0000' + e.to : e.to + '\u0000' + e.from];
        var mids = inner.map(function (p) { return p.slice(); });
        // The layout routes from the node's middle: bends behind a port's side would hook back
        // across the node, so a wire from a port only keeps the bends in front of it.
        var ahead = function (p, q, port) { return (p[0] - q[0]) * port.nx + (p[1] - q[1]) * port.ny > reach * 0.5; };
        if (pa) while (mids.length && !ahead(mids[0], head[0], pa)) mids.shift();
        if (pb) while (mids.length && !ahead(mids[mids.length - 1], tail[1], pb)) mids.pop();
        if (group.length > 1 && a !== b) {
          var i = group.indexOf(e), off = (i - (group.length - 1) / 2) * 34 * S;
          if (e.from > e.to) off = -off;
          var s0 = head[0], t0 = tail[tail.length - 1];
          var len = Math.hypot(t0[0] - s0[0], t0[1] - s0[1]) || 1;
          var px = -(t0[1] - s0[1]) / len * off, py = (t0[0] - s0[0]) / len * off;
          if (!mids.length) mids = [[(s0[0] + t0[0]) / 2, (s0[1] + t0[1]) / 2]];
          mids = mids.map(function (p) { return [p[0] + px, p[1] + py]; });
        }
        pts = head.concat(mids, tail);
      }
      e.pts = sample(pts);
      var mid = e.pts[Math.floor(SAMPLES / 2)];
      e.lx = mid[0]; e.ly = mid[1];
    });
  }

  function addv(a, b) { return [a[0] + b[0], a[1] + b[1]]; }

  // Scale and offset that fit the frame in the stage.
  function fit(f) {
    var x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
    function add(x, y) { x0 = Math.min(x0, x); y0 = Math.min(y0, y); x1 = Math.max(x1, x); y1 = Math.max(y1, y); }
    f.nodes.forEach(function (n) { add(n.x - n.w / 2, n.y - n.h / 2); add(n.x + n.w / 2, n.y + n.h / 2); });
    f.edges.forEach(function (e) {
      e.pts.forEach(function (p) { add(p[0], p[1]); });
      if (e.label) { add(e.lx - e.lw / 2, e.ly - e.lh / 2); add(e.lx + e.lw / 2, e.ly + e.lh / 2); }
    });
    if (x0 === Infinity) return { k: 1, tx: 0, ty: 0 };
    var pad = 14 * S;
    var top = legend.childElementCount ? legend.offsetHeight + 8 * S : 0;
    var W = Math.max(1, stage.clientWidth), H = Math.max(1, stage.clientHeight - top);
    var bw = x1 - x0 + 2 * pad, bh = y1 - y0 + 2 * pad;
    var k = Math.min(W / bw, H / bh, MAX_ZOOM);
    return { k: k, tx: W / 2 - k * (x0 + x1) / 2, ty: top + H / 2 - k * (y0 + y1) / 2 };
  }

  // ---------------------------------------------------------------------------------------------
  // Drawing and animation.

  var nodeEls = {}, edgeEls = {};
  var shown = null; // what is on screen: {nodes: {id: state}, edges: {key: state}, fit}
  var target = null, anim = null;

  function nodeEl(id) {
    var o = nodeEls[id];
    if (o) return o;
    var g = el('g', { class: 'node' }, gNodes);
    o = { g: g, shape: el('path', { class: 'shape' }, g), text: el('g', {}, g), ports: el('g', {}, g) };
    g.addEventListener('click', function () {
      if (!target || !target.byId[id]) return;
      g.animate([{ opacity: 0.55 }, { opacity: 1 }], { duration: 260 });
      window.minerva.send(JSON.stringify({ node: id, step: step + 1 }));
    });
    nodeEls[id] = o;
    return o;
  }

  function edgeEl(key) {
    var o = edgeEls[key];
    if (o) return o;
    var lg = el('g', { class: 'elabel' }, gLabels);
    o = { path: el('path', { class: 'edge' }, gEdges), label: lg, rect: el('rect', {}, lg), text: el('text', {}, lg) };
    edgeEls[key] = o;
    return o;
  }

  // Content (text, colors, classes) of a node or edge: set at the start of a transition.
  function dressNode(n) {
    var o = nodeEl(n.id);
    o.g.setAttribute('class', 'node' + (n.hl ? ' hl' : ''));
    o.shape.style.stroke = n.fill || 'var(--border2)';
    o.shape.style.fill = n.fill ? 'color-mix(in srgb, ' + n.fill + ' 20%, var(--surface))' : 'var(--surface2)';
    while (o.text.firstChild) o.text.removeChild(o.text.firstChild);
    var lh = FS.label * 1.25, top = (n.shape === 'tri' ? n.h / 6 : 0) - n.th / 2;
    n.lines.forEach(function (l, i) {
      var t = el('text', { class: 'label', x: 0, y: top + lh * (i + 0.5) }, o.text);
      t.style.fontSize = FS.label + 'px';
      t.textContent = l;
    });
    if (n.sub) {
      var s = el('text', { class: 'sub', x: 0, y: top + lh * n.lines.length + FS.sub * 0.65 }, o.text);
      s.style.fontSize = FS.sub + 'px';
      s.textContent = n.sub;
    }
    while (o.ports.firstChild) o.ports.removeChild(o.ports.firstChild);
    n.ports.forEach(function (p) {
      var g = el('g', { class: 'port' }, o.ports);
      var c = el('circle', { r: 4.5 * S }, g);
      c.style.stroke = n.fill || 'var(--border2)';
      var t = null;
      if (p.label) {
        t = el('text', {}, g);
        t.style.fontSize = FS.port + 'px';
        t.textContent = p.label;
      }
      p.el = { c: c, t: t };
    });
  }

  function dressEdge(e) {
    var o = edgeEl(e.key);
    o.path.setAttribute('class', 'edge' + (e.hl ? ' hl' : '') + (e.dash ? ' dash' : ''));
    var m = 'url(#' + (e.hl ? 'arrow-hl' : 'arrow') + ')';
    if (e.end) o.path.setAttribute('marker-end', m); else o.path.removeAttribute('marker-end');
    if (e.start) o.path.setAttribute('marker-start', m); else o.path.removeAttribute('marker-start');
    o.label.setAttribute('class', 'elabel' + (e.hl ? ' hl' : ''));
    o.label.style.display = e.label ? '' : 'none';
    o.text.textContent = e.label || '';
    o.text.style.fontSize = FS.edge + 'px';
    if (e.label) {
      o.rect.setAttribute('x', -e.lw / 2);
      o.rect.setAttribute('y', -e.lh / 2);
      o.rect.setAttribute('width', e.lw);
      o.rect.setAttribute('height', e.lh);
      o.rect.setAttribute('rx', 6 * S);
    }
  }

  function nodeState(n, f, op) {
    var ports = {};
    n.ports.forEach(function (p) { ports[p.id] = [p.dx, p.dy, p.nx, p.ny]; });
    return { x: n.x, y: n.y, w: n.w, h: n.h, op: op, sc: 1, shape: n.shape, ports: ports, node: n };
  }
  function edgeState(e, f, op) { return { pts: e.pts, lx: e.lx, ly: e.ly, op: op, edge: e }; }
  function opacityOf(f, hl) { return f.dim && !hl ? 0.5 : 1; }

  function lerp(a, b, t) { return a + (b - a) * t; }

  function drawNode(id, v) {
    var o = nodeEls[id];
    var n = v.node;
    o.g.setAttribute('transform', 'translate(' + v.x.toFixed(2) + ',' + v.y.toFixed(2) + ') scale(' + v.sc.toFixed(3) + ')');
    o.g.style.opacity = v.op;
    o.shape.setAttribute('d', shapePath(v.shape, v.w, v.h));
    n.ports.forEach(function (p) {
      var q = v.ports[p.id];
      if (!q || !p.el) return;
      p.el.c.setAttribute('cx', q[0]);
      p.el.c.setAttribute('cy', q[1]);
      if (p.el.t) {
        var inset = FS.port * 0.95;
        p.el.t.setAttribute('x', q[0] - q[2] * inset * 1.6);
        p.el.t.setAttribute('y', q[1] - q[3] * inset);
      }
    });
  }

  function drawEdge(key, v) {
    var o = edgeEls[key];
    o.path.setAttribute('d', 'M' + v.pts.map(function (p) { return p[0].toFixed(1) + ',' + p[1].toFixed(1); }).join('L'));
    o.path.style.opacity = v.op;
    o.label.setAttribute('transform', 'translate(' + v.lx.toFixed(1) + ',' + v.ly.toFixed(1) + ')');
    // A dimmed label stays on its plate, so the wire under it does not show through.
    o.text.style.opacity = v.op;
    o.rect.style.opacity = Math.min(1, v.op / 0.5);
  }

  function drawFit(v) {
    view.setAttribute('transform', 'translate(' + v.tx.toFixed(2) + ',' + v.ty.toFixed(2) + ') scale(' + v.k.toFixed(4) + ')');
  }

  function ease(t) { return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2; }

  // Moves what is on screen to frame f: animated unless instant.
  function show(f, instant) {
    target = f;
    renderLegend();
    var to = { nodes: {}, edges: {}, fit: fit(f) };
    f.nodes.forEach(function (n) { dressNode(n); to.nodes[n.id] = nodeState(n, f, opacityOf(f, n.hl)); });
    f.edges.forEach(function (e) { dressEdge(e); to.edges[e.key] = edgeState(e, f, opacityOf(f, e.hl)); });
    empty.textContent = f.nodes.length ? '' : '(no nodes)';
    if (anim) { cancelAnimationFrame(anim.raf); clearTimeout(anim.late); }
    anim = null;
    var from = shown;
    // A page that is not drawn (a hidden window) gets no animation frames: no animation then.
    if (!from || instant || document.hidden) {
      finish(to);
      return;
    }
    var t0 = performance.now();
    var a = anim = { raf: 0, late: 0 };
    var done = function () {
      if (anim !== a) return;
      cancelAnimationFrame(a.raf);
      clearTimeout(a.late);
      anim = null;
      finish(to);
    };
    var tick = function (now) {
      if (anim !== a) return;
      var t = Math.min(1, (now - t0) / DURATION), k = ease(t);
      frame(from, to, k, t);
      if (t < 1) a.raf = requestAnimationFrame(tick);
      else done();
    };
    a.raf = requestAnimationFrame(tick);
    // And if frames stop coming halfway, the step still ends where it should.
    a.late = setTimeout(done, DURATION + 250);
  }

  function frame(from, to, k, t) {
    var cur = { nodes: {}, edges: {}, fit: null };
    var id, a, b;
    for (id in to.nodes) {
      b = to.nodes[id];
      a = from.nodes[id];
      if (!a) {
        var tin = Math.max(0, (t - 0.25) / 0.75);
        cur.nodes[id] = Object.assign({}, b, { op: b.op * tin, sc: lerp(0.6, 1, ease(tin)) });
      } else {
        var ports = {};
        for (var pid in b.ports) {
          var pa = a.ports[pid] || b.ports[pid], pb = b.ports[pid];
          ports[pid] = [lerp(pa[0], pb[0], k), lerp(pa[1], pb[1], k), pb[2], pb[3]];
        }
        cur.nodes[id] = {
          x: lerp(a.x, b.x, k), y: lerp(a.y, b.y, k), w: lerp(a.w, b.w, k), h: lerp(a.h, b.h, k),
          op: lerp(a.op, b.op, k), sc: lerp(a.sc, 1, k), shape: b.shape, ports: ports, node: b.node
        };
      }
      drawNode(id, cur.nodes[id]);
    }
    for (id in from.nodes) {
      if (to.nodes[id]) continue;
      a = from.nodes[id];
      var tout = Math.min(1, t / 0.5);
      cur.nodes[id] = Object.assign({}, a, { op: a.op * (1 - tout), sc: lerp(a.sc, 0.6, tout) });
      if (nodeEls[id]) drawNode(id, cur.nodes[id]);
    }
    for (id in to.edges) {
      b = to.edges[id];
      a = from.edges[id];
      if (!a) {
        var ein = Math.max(0, (t - 0.4) / 0.6);
        cur.edges[id] = Object.assign({}, b, { op: b.op * ein });
      } else {
        cur.edges[id] = {
          pts: b.pts.map(function (p, i) { return [lerp(a.pts[i][0], p[0], k), lerp(a.pts[i][1], p[1], k)]; }),
          lx: lerp(a.lx, b.lx, k), ly: lerp(a.ly, b.ly, k), op: lerp(a.op, b.op, k), edge: b.edge
        };
      }
      drawEdge(id, cur.edges[id]);
    }
    for (id in from.edges) {
      if (to.edges[id]) continue;
      a = from.edges[id];
      cur.edges[id] = Object.assign({}, a, { op: a.op * Math.max(0, 1 - t / 0.4) });
      if (edgeEls[id]) drawEdge(id, cur.edges[id]);
    }
    cur.fit = { k: lerp(from.fit.k, to.fit.k, k), tx: lerp(from.fit.tx, to.fit.tx, k), ty: lerp(from.fit.ty, to.fit.ty, k) };
    drawFit(cur.fit);
    shown = cur;
  }

  function finish(to) {
    var id;
    for (id in nodeEls) {
      if (!to.nodes[id]) { gNodes.removeChild(nodeEls[id].g); delete nodeEls[id]; }
    }
    for (id in edgeEls) {
      if (!to.edges[id]) {
        gEdges.removeChild(edgeEls[id].path);
        gLabels.removeChild(edgeEls[id].label);
        delete edgeEls[id];
      }
    }
    for (id in to.nodes) drawNode(id, to.nodes[id]);
    for (id in to.edges) drawEdge(id, to.edges[id]);
    drawFit(to.fit);
    shown = to;
  }

  function renderLegend() {
    var kinds = Object.keys(kindColors);
    var html = kinds.length > 1 ? kinds : [];
    while (legend.firstChild) legend.removeChild(legend.firstChild);
    html.forEach(function (k) {
      var s = document.createElement('span'), i = document.createElement('i');
      i.style.background = kindColors[k];
      s.appendChild(i);
      s.appendChild(document.createTextNode(k));
      legend.appendChild(s);
    });
  }

  // ---------------------------------------------------------------------------------------------
  // Steps.

  var data = null, frames = [], step = 0;

  function go(i, instant) {
    if (!frames.length) return;
    step = Math.max(0, Math.min(frames.length - 1, i));
    var before = null;
    if (target) {
      before = {};
      target.nodes.forEach(function (n) { before[n.id] = { x: n.x, y: n.y }; });
    }
    var f;
    try {
      f = build(frames[step], data, before);
    } catch (err) {
      console.error('graph layout failed: ' + (err && err.message || err));
      return;
    }
    show(f, instant);
    var many = frames.length > 1;
    bar.className = many || f.caption ? 'on' : '';
    prev.style.display = next.style.display = count.style.display = many ? '' : 'none';
    prev.disabled = step === 0;
    next.disabled = step === frames.length - 1;
    count.textContent = (step + 1) + ' / ' + frames.length;
    caption.textContent = f.caption;
    window.minerva.state(JSON.stringify({ step: step + 1, of: frames.length, caption: f.caption }));
  }

  function load(d, first) {
    var askedBefore = data && data.step;
    data = d || {};
    frames = data.frames && data.frames.length ? data.frames : [{ nodes: [], edges: [] }];
    prepare(data);
    var wanted = data.step && data.step !== askedBefore ? data.step - 1 : step;
    if (first) wanted = (data.step || 1) - 1;
    // The fit leaves room for the step bar: lay out once it is in place.
    bar.className = frames.length > 1 || frames[0].caption ? 'on' : '';
    go(wanted, first);
  }

  prev.addEventListener('click', function () { go(step - 1); });
  next.addEventListener('click', function () { go(step + 1); });
  window.addEventListener('keydown', function (e) {
    if (e.key === 'ArrowLeft') go(step - 1);
    if (e.key === 'ArrowRight') go(step + 1);
  });
  var resizing = 0;
  window.addEventListener('resize', function () {
    clearTimeout(resizing);
    resizing = setTimeout(function () {
      if (!target || anim) return;
      shown.fit = fit(target);
      drawFit(shown.fit);
    }, 60);
  });

  window.minerva.onData = function (d) { load(d, false); };
  load(window.minerva.data, true);
  // For tests: the page's step controls.
  window.minervaGraph = { go: function (i) { go(i - 1); }, step: function () { return step + 1; } };
})();
