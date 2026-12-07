/*
 * RAM Manager - Dashboard (voce di primo livello "RAM Manager").
 *
 * STRUTTURA NATIVA PVE (riferimento: PVE.redis.ClusterCard / PVE.dc.Summary):
 *   - Ext.panel.Panel scrollable, bodyPadding 5, layout 'column', minWidth
 *     700, defaults { padding: 5, columnWidth: 1 }
 *   - Stato, Risorse e griglia Container LXC sono figlie DIRETTE della
 *     card: Proxmox.Utils.updateColumnWidth assegna 1/factor a tutte,
 *     come la griglia Istanze di Redis e Resources del Sommario.
 *   - indicatori con pmxInfoWidget (Proxmox.widget.Info), gli stessi usati
 *     da PVE.node.StatusView: nessun tpl HTML proprietario
 *   - pveHealthWidget per lo stato complessivo
 *   - proxmoxGauge per gli indicatori circolari
 *   - Ext.grid.GridPanel stateful con tbar + campo ricerca, estesa a
 *     tutta l'altezza residua della pagina da relayoutGrid (niente
 *     spazio vuoto)
 *
 * Nessun componente proprietario, nessun CSS dedicato.
 */
Ext.ns('PVE.rammanager');

Ext.define('PVE.rammanager.Dashboard', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerDashboard',

    scrollable: true,
    bodyPadding: 5,

    // Carica una sola volta alla prima visualizzazione reale: le card create
    // da activateCard non emettono 'activate'.
    _maybeLoad: function() {
        var me = this;
        if (me._loaded) {
            return;
        }
        me._loaded = true;
        me.load();
        if (me.ticker) { me.ticker.startUpdate(); }
    },

    initComponent: function() {
        var me = this;

        // --- Store della griglia ---
        me.gridStore = Ext.create('Ext.data.Store', {
            fields: [
                'vmid', 'name', 'node', 'status', 'mode', 'enabled',
                'max_mib', 'used_mib', 'used_pct', 'target_pct',
                'tolerance_pct', 'state',
            ],
            proxy: { type: 'memory' },
            sorters: [{ property: 'vmid', direction: 'ASC' }],
        });

        // Riga informativa: pattern identico a PVE.node.StatusView.
        var info = function(cfg) {
            return Ext.apply({
                xtype: 'pmxInfoWidget',
                padding: '2 20',
                printBar: false,
            }, cfg);
        };

        // Pannello "Stato": IDENTICO a PVE.redis.ClusterCard.
        // hbox a 3 colonne, altezza 250 COME "Risorse" (allineati nella
        // stessa riga quando sono affiancati). Non usa il layout 'table':
        // quello e' della StatusView del nodo, mentre la pagina di
        // riferimento (Redis) usa hbox.
        var statusPanel = {
            xtype: 'panel',
            title: gettext('Stato'),
            height: 250,
            layout: { type: 'hbox', align: 'stretch' },
            defaults: {
                flex: 1,
                xtype: 'box',
                style: { 'text-align': 'center' },
            },
            items: [
                {
                    xtype: 'pveHealthWidget',
                    itemId: 'clusterstatus',
                    title: gettext('Stato orchestratore'),
                },
                {
                    // Contatori: box con tpl, come il nodestatus di Redis.
                    itemId: 'counters',
                    data: { managed: 0, auto: 0, issues: 0 },
                    tpl: [
                        '<h3>' + gettext('Container') + '</h3><br />',
                        '<div style="width:150px;margin:auto;font-size:12pt">',
                        '<div class="left-aligned">',
                        '<i class="good fa fa-fw fa-check">&nbsp;</i>',
                        gettext('Gestiti'), '</div>',
                        '<div class="right-aligned">{managed}</div>',
                        '<br /><br />',
                        '<div class="left-aligned">',
                        '<i class="warning fa fa-fw fa-bolt">&nbsp;</i>',
                        gettext('Automatici'), '</div>',
                        '<div class="right-aligned">{auto}</div>',
                        '<br /><br />',
                        '<div class="left-aligned">',
                        '<i class="critical fa fa-fw fa-times">&nbsp;</i>',
                        gettext('Problemi'), '</div>',
                        '<div class="right-aligned">{issues}</div>',
                        '</div>',
                    ],
                },
                {
                    xtype: 'pveHealthWidget',
                    itemId: 'policy',
                    title: gettext('Politica'),
                },
            ],
        };

        // Pannello Risorse: stesso schema di PVE.dc.Summary ("Resources"),
        // con gauge ad arco nativi affiancati.
        //
        // FIX ARCO: dentro il gauge il canvas 'polar' viene misurato alla
        // prima renderizzazione, quando la colonna hbox non ha ancora
        // distribuito le larghezze: resta ~90px invece di allargarsi al
        // gauge, schiacciando la mezzaluna in un rettangolo verticale
        // ("arco fuori asse"). Si forza la larghezza del canvas e si
        // ricentra lo sprite ad ogni render/resize.
        var syncGaugeWidth = function(g) {
            if (!g || !g.rendered) { return; }
            var chart = g.down('polar');
            if (!chart) { return; }
            var want = g.getWidth();
            if (Math.abs(chart.getWidth() - want) > 2) {
                chart.setWidth(want);
            }
            // ricentra la percentuale al centro del nuovo canvas
            var v = chart.getSeries()[0].getValue() / 100;
            if (g._lastVal !== undefined && g._lastVal !== null) {
                v = g._lastVal;
            }
            g.updateValue(v);
        };

        var gaugePanel = {
            xtype: 'panel',
            title: gettext('Risorse'),
            height: 250,
            layout: { type: 'hbox', align: 'stretch' },
            defaults: {
                xtype: 'proxmoxGauge',
                flex: 1,
            },
            listeners: {
                afterrender: function(p) {
                    p.query('proxmoxGauge').forEach(syncGaugeWidth);
                },
                resize: function(p) {
                    p.query('proxmoxGauge').forEach(syncGaugeWidth);
                },
            },
            items: [
                // Come nel nativo: le soglie sono PER-GAUGE, non nei
                // defaults (CPU e Storage non le hanno). L'Allocazione e'
                // informativa: arrivare al target (100%) non e' un errore.
                {
                    title: gettext('Memoria CT'),
                    itemId: 'memct',
                    warningThreshold: 0.9,
                    criticalThreshold: 0.975,
                },
                {
                    title: gettext('RAM host'),
                    itemId: 'memhost',
                    warningThreshold: 0.9,
                    criticalThreshold: 0.975,
                },
                {
                    title: gettext('Allocazione'),
                    itemId: 'target',
                    // Le soglie di default di GaugeWidget (0.6/0.9)
                    // colorerebbero di rosso il valore 100% (= esattamente
                    // al target, che e' corretto). Soglie fuori scala: il
                    // valore e' sempre clampato a 1, quindi mai colorate.
                    warningThreshold: 2,
                    criticalThreshold: 3,
                },
            ],
        };

        me.grid = Ext.create('Ext.grid.Panel', {
            // La griglia e' figlia diretta della card e partecipa al layout
            // a colonne come la griglia Istanze di Redis / Resources di
            // dc.Summary: columnWidth assegnato da updateColumnWidth
            // (factor=1 -> larghezza piena; mai larghezza fissa o overflow).
            xtype: 'grid',
            title: gettext('Container LXC'),
            iconCls: 'fa fa-database',
            border: false,
            // Altezza iniziale 250, NON stateful: con stateful ExtJS
            // ripristinerebbe un'altezza salvata in precedenza (360),
            // sovrascrivendo il valore di progetto. A runtime la griglia
            // viene estesa da relayoutGrid fino a riempire l'altezza
            // residua della pagina, eliminando lo spazio vuoto sotto la
            // tabella. 250 resta l'altezza minima quando la finestra e'
            // piu' bassa del contenuto (si torna alla scrollbar).
            height: 250,
            store: me.gridStore,
            plugins: 'gridfilters',
            columns: [
                { text: gettext('Stato'), dataIndex: 'status', filter: { type: 'string' }, width: 100,
                  renderer: function(v) {
                      var run = v === 'running';
                      return '<i class="fa fa-fw ' +
                          (run ? 'fa-play-circle good' : 'fa-stop-circle') +
                          '"></i> ' + Ext.htmlEncode(run
                              ? gettext('attivo') : gettext('fermo'));
                  } },
                { text: gettext('Nome'), dataIndex: 'name', filter: { type: 'string' }, width: 170,
                  renderer: function(v, meta, rec) {
                      return '<i class="fa fa-cube"></i> ' +
                          Ext.htmlEncode(v || ('CT ' + rec.get('vmid')));
                  } },
                { text: gettext('VMID'), dataIndex: 'vmid', filter: { type: 'number' }, width: 70 },
                { text: gettext('RAM assegnata'), dataIndex: 'max_mib',
                  width: 125,
                  renderer: function(v) {
                      return PVE.rammanager.Utils.fmtMib(v);
                  } },
                { text: gettext('RAM utilizzata'), dataIndex: 'used_mib',
                  width: 125,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.max_mib) { return '-'; }
                      return PVE.rammanager.Utils.fmtBytes((v || 0) * 1048576);
                  } },
                { text: gettext('Utilizzo'), dataIndex: 'used_pct', width: 85,
                  renderer: function(v) {
                      return (v === null || v === undefined) ? '-' : v + ' %';
                  } },
                { text: gettext('Target'), dataIndex: 'target_pct', width: 75,
                  renderer: function(v) { return v + ' %'; } },
                { text: gettext('Tolleranza'), dataIndex: 'tolerance_pct',
                  // 145px: il renderer produce "±3 % [87.0–93.0]" (17
                  // caratteri); con 95px veniva troncato con i puntini.
                  width: 145,
                  renderer: function(v, meta, rec) {
                      return PVE.rammanager.Utils.fmtTolerance(
                          v, rec.data.target_pct);
                  } },
                { text: gettext('Modalità'), dataIndex: 'mode', filter: { type: 'string' }, width: 110,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.enabled) {
                          return gettext('non gestito');
                      }
                      return PVE.rammanager.Utils.modeRenderer(v);
                  } },
                { text: gettext('Monitoraggio'), dataIndex: 'state', flex: 1,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.enabled) {
                          return '-';
                      }
                      var m = PVE.rammanager.Utils.stateMeta(v);
                      return '<span class="' + m.c + '">' + m.t + '</span>';
                  } },
            ],
            tbar: [
                '->',
                gettext('Filtro') + ':',
                ' ',
                {
                    xtype: 'textfield',
                    itemId: 'search',
                    width: 200,
                    enableKeyEvents: true,
                    // buffer come i filtri nativi PVE (ResourceGrid):
                    // niente ricalcolo a ogni tasto premuto.
                    buffer: 500,
                    listeners: {
                        change: function(fld, value) {
                            me.gridStore.clearFilter();
                            if (value) {
                                me.gridStore.filterBy(function(rec) {
                                    var d = rec.getData();
                                    return String(d.name || '')
                                            .toLowerCase()
                                            .indexOf(value.toLowerCase()) >= 0 ||
                                        String(d.vmid).indexOf(value) >= 0;
                                });
                            }
                        },
                    },
                },
                {
                    text: gettext('Aggiorna'),
                    iconCls: 'fa fa-refresh',
                    handler: function() { me.load(); },
                },
            ],
        });

        Ext.apply(me, {
            // Struttura IDENTICA a PVE.redis.ClusterCard (e a PVE.dc.Summary):
            // la card STESSA e' il contenitore a colonne; Stato, Risorse e
            // griglia sono figlie dirette con columnWidth gestito da
            // Proxmox.Utils.updateColumnWidth. Nessun contenitore intermedio:
            // un itemcontainer annidato con layout 'auto' sulla card non viene
            // ridimensionato dal genitore e conserva una larghezza stantia
            // (difetto misurato: 1045px dentro una card da 1014px).
            layout: 'column',
            minWidth: 700,
            defaults: {
                padding: 5,
                columnWidth: 1,
            },
            items: [
                statusPanel,
                gaugePanel,
                // Figlia diretta della card come la griglia Istanze di Redis:
                // con factor=1 occupa tutta la larghezza (1004px misurati),
                // su viewport ultra-larghi partecipa alle colonne come nel
                // Sommario nativo. Altezza estesa da relayoutGrid.
                me.grid,
            ],
            listeners: {
                afterrender: function() {
                    me._maybeLoad();
                    // Il body puo' cambiare altezza DOPO il resize della card
                    // (cascata del workspace): l'evento 'resize' nativo di
                    // Element (ResizeSensor ExtJS) ricalcola con le misure
                    // definitive, eliminando il gap residuo in fondo pagina.
                    me.mon(me.body, 'resize', function() {
                        me.relayoutGrid();
                    });
                },
                show: function() { me._maybeLoad(); },
            },
        });

        me.callParent();

        me.healthW = me.down('#clusterstatus');
        me.gMemCt = me.down('#memct');
        me.gMemHost = me.down('#memhost');
        me.gTarget = me.down('#target');

        var sp = Ext.state.Manager.getProvider();
        // Come PVE.node.Summary: updateColumnWidth va invocato sulla card
        // stessa (che E' il contenitore a colonne), non su un contenitore
        // interno, altrimenti i columnWidth dei figli non vengono ricalcolati.
        me.mon(sp, 'statechange', function(provider, key) {
            if (key === 'summarycolumns') {
                me.relayoutGrid();
            }
        });
        me.on('resize', function() { me.relayoutGrid(); });
        // Convergenza: dopo ogni passata di layout la griglia viene
        // riallineata se la misura del corpo era transitoria durante il
        // resize (evento nativo Ext, nessun timer; setHeight solo se il
        // delta e' significativo per evitare loop di layout).
        me.on('afterlayout', function() { me.relayoutGrid(); });

        // Refresh periodico come le viste native (UpdateStore come timer
        // puro, stesso pattern del pannello Container): nessun setInterval
        // manuale, stop e destroy gestiti alla distruzione della card.
        me.ticker = Ext.create('Proxmox.data.UpdateStore', {
            interval: 5000,
        });
        me.mon(me.ticker, 'load', function() { me.load(); });
        me.on('destroy', function() {
            if (me.ticker) {
                me.ticker.stopUpdate();
                me.ticker.destroy();
            }
        });
    },

    // Estende la griglia "Container LXC" a tutta l'altezza disponibile:
    // la card resta scrollabile (pattern PVE.node.Summary), ma con la
    // griglia alta quanto il corpo della pagina il contenuto riempie
    // esattamente la vista e lo spazio vuoto sotto la tabella sparisce.
    // Se la finestra e' piu' bassa dell'altezza minima di progetto (250)
    // si torna al comportamento precedente: scrollbar della card.
    relayoutGrid: function() {
        var me = this;
        if (!me.rendered || !me.grid) { return; }

        // Aggiornamento colonne responsive (meccanismo nativo PVE):
        // la card e' il contenitore a colonne, come in PVE.redis.ClusterCard.
        Proxmox.Utils.updateColumnWidth(me);

        var bodyH = me.body ? me.body.getHeight() : 0;
        if (bodyH < 100) { return; }

        // Spazio occupato sopra la griglia, relativo al corpo della card:
        // posizione della griglia MENO la posizione del body (include il
        // bodyPadding superiore). 500 con i pannelli impilati (factor=1),
        // ~250 quando affiancati su viewport ultra-larghi.
        var topH = me.body ? (me.grid.getY() - me.body.getY()) : 500;
        if (!(topH > 0)) { topH = 500; }

        // bodyPadding verticale 5+5. La griglia, figlia diretta della
        // card, si estende sotto l'intera riga superiore, compresa la
        // zona sotto "Risorse" quando i pannelli sono affiancati.
        var want = Math.max(250, bodyH - 10 - topH);
        if (Math.abs((me.grid.getHeight() || 0) - want) > 2) {
            me.grid.setHeight(want);
        }
    },

    load: function() {
        var me = this;
        me.loadSeq = (me.loadSeq || 0) + 1;
        var seq = me.loadSeq;
        return Promise.all([
            PVE.rammanager.API.get('/containers'),
            PVE.rammanager.API.get('/config'),
        ]).then(function(res) {
            if (me.destroyed || seq !== me.loadSeq) { return; }
            me.renderData(res[0] || [], res[1] || {});
        }).catch(function(err) {
            if (me.destroyed || seq !== me.loadSeq) { return; }
            if (me.healthW) {
                me.healthW.updateHealth({
                    iconCls: PVE.Utils.get_health_icon('critical', true),
                    text: err.message || gettext('dati non disponibili'),
                });
            }
        });
    },

    renderData: function(rows, cfg) {
        var me = this;
        var U = PVE.rammanager.Utils;
        var g = cfg.global || {};

        var managed = rows.filter(function(r) { return r.enabled; });
        var auto = managed.filter(function(r) {
            return r.mode === 'automatic';
        }).length;
        var issues = rows.filter(function(r) {
            var s = (r.controller || {}).state;
            return s === 'error' || s === 'mismatch';
        }).length;

        // --- Stato orchestratore ---
        var ok = issues === 0;
        me.healthW.updateHealth({
            iconCls: PVE.Utils.get_health_icon(
                ok ? (managed.length > 0 ? 'good' : 'warning') : 'warning',
                true),
            text: managed.length === 0
                ? gettext('Nessun container gestito')
                : (ok
                    ? Ext.String.format(
                        gettext('{0} container gestiti correttamente'),
                        managed.length)
                    : Ext.String.format(
                        gettext('{0} container con problemi'), issues)),
        });

        // --- Colonna centrale: box con tpl (come nodestatus di Redis) ---
        var cw = me.down('#counters');
        cw.update(Ext.apply(cw.data, {
            managed: managed.length,
            auto: auto,
            issues: issues,
        }));

        // --- Colonna destra: pveHealthWidget "Politica" ---
        me.down('#policy').updateHealth({
            iconCls: 'fa fa-fw fa-balance-scale',
            text: g.target_pct + ' % \u00B1 ' + g.tolerance_pct +
                ' % \u00B7 ' + U.modeMeta(g.mode || 'disabled').t +
                ' \u00B7 riserva ' + U.fmtMib(g.host_reserve),
        });

        // --- Gauge ---
        var sumUsed = 0, sumAssigned = 0, sumTarget = 0;
        rows.forEach(function(r) {
            if (r.used) { sumUsed += Number(r.used); }
            if (r.max_mib) { sumAssigned += Number(r.max_mib) * 1048576; }
            if (r.target_mib) { sumTarget += Number(r.target_mib) * 1048576; }
        });

        var memCt = sumAssigned > 0 ? sumUsed / sumAssigned : 0;
        me.gMemCt._lastVal = Math.min(1, memCt);
        me.gMemCt.updateValue(
            Math.min(1, memCt),
            sumAssigned > 0
                ? (memCt * 100).toFixed(2) + '% (' + U.fmtBytes(sumUsed) +
                  ' ' + gettext('di') + ' ' + U.fmtBytes(sumAssigned) + ')'
                : gettext('N/D'));

        var host = cfg.host || {};
        var hostUsed = (host.total || 0) - (host.available || 0);
        var hostPct = host.total > 0 ? hostUsed / host.total : 0;
        me.gMemHost._lastVal = Math.min(1, hostPct);
        me.gMemHost.updateValue(
            Math.min(1, hostPct),
            host.total > 0
                ? (hostPct * 100).toFixed(2) + '% (' + U.fmtBytes(hostUsed) +
                  ' ' + gettext('di') + ' ' + U.fmtBytes(host.total) + ')'
                : gettext('N/D'));

        var ratio = sumTarget > 0 ? sumAssigned / sumTarget : 0;
        me.gTarget._lastVal = Math.min(1, ratio);
        me.gTarget.updateValue(
            Math.min(1, ratio),
            sumTarget > 0
                // Testo corto: con la forma lunga "(% / %)" andava a capo
                // su due righe nei gauge stretti, sfondando il riquadro.
                ? (ratio * 100).toFixed(1) + '% ' + gettext('del target')
                : gettext('N/D'));

        // --- Griglia: aggiornamento incrementale ---
        var newData = rows.map(function(r) {
            var c = r.controller || {};
            return {
                vmid: r.vmid,
                name: r.name,
                node: r.node,
                status: r.status,
                mode: r.mode,
                enabled: r.enabled,
                max_mib: r.max_mib,
                used_mib: r.used_mib,
                used_pct: r.used_pct,
                target_pct: r.target_pct,
                tolerance_pct: r.tolerance_pct,
                state: c.state,
            };
        });

        var store = me.gridStore;
        var seen = {};
        newData.forEach(function(d) { seen[d.vmid] = d; });

        var toRemove = [];
        store.each(function(rec) {
            if (!seen[rec.get('vmid')]) { toRemove.push(rec); }
        });
        if (toRemove.length) { store.remove(toRemove); }

        store.suspendEvents();
        newData.forEach(function(d) {
            var rec = store.findRecord('vmid', d.vmid, 0, false, false, true);
            if (!rec) {
                store.add(Ext.create('Ext.data.Model', d));
                return;
            }
            var changed = false;
            Object.keys(d).forEach(function(k) {
                if (rec.get(k) !== d[k]) { changed = true; }
            });
            if (changed) {
                rec.beginEdit();
                rec.set(d);
                rec.endEdit(true);
                rec.commit(true);
            }
        });
        store.resumeEvents();
    },
});
