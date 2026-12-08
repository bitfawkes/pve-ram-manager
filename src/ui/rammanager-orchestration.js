/*
 * RAM Manager - viste di orchestrazione (Orchestrazione, Gruppi, Politiche,
 * Attività).
 *
 * Tutti i componenti sono NATIVI PVE:
 *   - Ext.grid.Panel con store 'memory' + stateful (pattern PVE.grid.ResourceGrid)
 *   - proxmoxGauge per gli indicatori
 *   - pmxInfoWidget per le righe informative
 *   - Ext.window.Window con buttons + '->' (pattern PVE.window.*)
 *   - Proxmox.Utils.API2Request per tutte le chiamate
 * Nessun framework alternativo, nessun componente custom che imiti PVE.
 */
Ext.ns('PVE.rammanager');

// Etichetta della provenienza del fabbisogno (floor_source): spiega da
// dove arriva il valore che determina il floor, cosi' un blocco non resta
// un numero senza contesto.
function floorSourceLabel(src) {
    var map = {
        current: gettext('da consumo corrente'),
        observed_peak: gettext('da picco osservato'),
        observed_peak_not_plausible: gettext('picco osservato scartato'),
        kernel_peak_no_history: gettext('da picco kernel (storico)'),
    };
    var t = map[src];
    return t ? ' \u00B7 ' + t : '';
}

// Pallini di stato del riepilogo.
//
// I colori NON sono definiti qui: si usano le classi native PVE
// `good` / `warning` / `critical` / `faded` definite in
// /usr/share/javascript/proxmox-widget-toolkit/css/ext6-pmx.css, cosi' il
// pannello segue il tema (chiaro/scuro) come ogni altro componente PVE.
//
// In precedenza questo blocco definiva quattro classi `.prm-bar-*` che non
// erano referenziate da nessun renderer (codice morto, rimosso).

// Model RRD per i grafici (come i pve-rrd-* nativi): `time` deve essere
// date/timestamp per l'asse temporale di proxmoxRRDChart.
Ext.define('rammanager-rrd', {
    extend: 'Ext.data.Model',
    fields: [
        'memtotal', 'memused', 'memavailable',
        'ctused', 'ctassigned', 'ctused_pct',
        { type: 'date', dateFormat: 'timestamp', name: 'time' },
    ],
});

/* ------------------------------------------------------------------ */
/* Helper condivisi: vivono nel singleton PVE.rammanager.Utils         */
/* (definito in rammanager.js, sempre caricato per primo).             */
/* ------------------------------------------------------------------ */

/*
 * Vista ORCHESTRAZIONE.
 * Mostra il piano calcolato dall'orchestratore (dry-run) con motivazione di
 * ogni decisione, e permette di applicare in blocco le variazioni proposte.
 */
Ext.define('PVE.rammanager.Orchestration', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerOrchestration',

    title: gettext('Orchestrazione'),
    iconCls: 'fa fa-sitemap',
    // Struttura IDENTICA a PVE.node.Summary: pannello scrollabile il cui
    // unico figlio e' il contenitore a colonne 'itemcontainer' (minWidth
    // 700), con pannelli impilati a piena larghezza. Il layout 'anchor'
    // con anchor 100% fa sì che itemcontainer segua SEMPRE la larghezza
    // della card (altezza naturale: la card resta scrollabile).
    scrollable: true,
    bodyPadding: 5,
    border: false,
    layout: 'anchor',
    defaults: { anchor: '100%' },

    initComponent: function() {
        var me = this;

        me.store = Ext.create('Ext.data.Store', {
            fields: [
                // Tipi espliciti (D11): il sorting deve restare numerico anche
                // se l'API restituisse stringhe. 'vmid' e i campi MiB sono
                // interi; used_pct e la frazione sono numerici.
                { name: 'vmid', type: 'int' },
                'name', 'node', 'group', 'priority', 'weight', 'mode',
                { name: 'current_mib', type: 'int' },
                { name: 'used_mib', type: 'int' },
                { name: 'used_pct', type: 'float' },
                { name: 'used_pct_frac', type: 'float' },
                'action', 'state', 'oom_state',
                { name: 'target_mib', type: 'int' },
                { name: 'floor_mib', type: 'int' },
                { name: 'oom', type: 'int' },
                { name: 'oom_kill', type: 'int' },
                { name: 'delta_oom', type: 'int' },
                { name: 'delta_oom_kill', type: 'int' },
                'floor_source',
                'reason', 'funded', 'reclaimed',
            ],
            proxy: { type: 'memory' },
            sorters: [{ property: 'vmid', direction: 'ASC' }],
        });

        // --- Testata nativa: riepilogo stile PVE.node.StatusView ---
        // Stesso linguaggio visivo del riepilogo istanza Redis: layout
        // 'table' a 2 colonne al 100%, pmxInfoWidget come default, barre
        // sottili sotto le percentuali, righe di dettaglio affiancate,
        // pallino di stato colorato e uptime nel titolo. Nessuna altezza
        // fissa: il pannello segue il contenuto, come nello screenshot.
        me.summaryPanel = {
            xtype: 'panel',
            itemId: 'summary',
            title: gettext('Situazione nodo'),
            iconCls: 'fa fa-tachometer',
            bodyPadding: '15 5 15 5',
            layout: {
                type: 'table',
                columns: 2,
                tableAttrs: { style: { width: '100%' } },
            },
            defaults: {
                xtype: 'pmxInfoWidget',
                padding: '0 10 5 10',
            },
            items: [
                // Misure: RAM utilizzata | RAM disponibile (rowspan 2)
                //                      | RAM totale
                {
                    itemId: 'used',
                    title: gettext('RAM utilizzata'),
                    iconCls: 'fa fa-fw pmx-itype-icon-memory pmx-icon',
                    printBar: true,
                    warningThreshold: 0.9,
                    criticalThreshold: 0.975,
                },
                {
                    itemId: 'avail',
                    title: gettext('RAM disponibile'),
                    iconCls: 'fa fa-fw fa-archive',
                    printBar: true,
                    rowspan: 2,
                },
                {
                    itemId: 'total',
                    title: gettext('RAM totale'),
                    iconCls: 'fa fa-fw fa-server',
                    printBar: false,
                },
                { xtype: 'box', colspan: 2, padding: '0 0 20 0' },
                {
                    itemId: 'budget',
                    title: gettext('Budget nodo'),
                    iconCls: 'fa fa-fw fa-calculator',
                    printBar: true,
                },
                {
                    itemId: 'reserve',
                    title: gettext('Riserva host'),
                    iconCls: 'fa fa-fw fa-shield',
                    printBar: true,
                },
                {
                    itemId: 'granted',
                    title: gettext('Da assegnare'),
                    iconCls: 'fa fa-fw fa-arrow-up warning',
                    printBar: true,
                },
                {
                    itemId: 'reclaimed',
                    title: gettext('Da recuperare'),
                    iconCls: 'fa fa-fw fa-arrow-down good',
                    printBar: true,
                },
                { xtype: 'box', colspan: 2, padding: '0 0 20 0' },
                // Dettagli di stato, righe affiancate come nello
                // screenshot (Stato | Variazioni, Budget/Riserva, ...).
                {
                    itemId: 'status',
                    title: gettext('Stato'),
                    printBar: false,
                },
                {
                    itemId: 'changes',
                    title: gettext('Variazioni proposte'),
                    printBar: false,
                },
                {
                    itemId: 'budgetreserve',
                    title: gettext('Budget / Riserva'),
                    printBar: false,
                },
                {
                    itemId: 'grantreclaim',
                    title: gettext('Assegnare / Recuperare'),
                    printBar: false,
                },
                {
                    itemId: 'blocked',
                    title: gettext('Bloccate'),
                    printBar: false,
                },
                {
                    itemId: 'node',
                    title: gettext('Nodo'),
                    printBar: false,
                },
            ],
        };

        // Grafici 2D NATIVI (proxmoxRRDChart) come nel Sommario del nodo:
        // oggetti config inseriti DIRETTAMENTE in itemcontainer (nessun
        // pannello involucro) e un unico RRDStore condiviso, pilotato dal
        // selettore nativo proxmoxRRDTypeSelector nella tbar della card.
        me.rrdStore = Ext.create('Proxmox.data.RRDStore', {
            rrdurl: '/api2/json/rammanager/rrddata',
            model: 'rammanager-rrd',
            interval: 30000,
        });

        me.chartHostPanel = {
            xtype: 'proxmoxRRDChart',
            title: gettext('Memoria nodo'),
            store: me.rrdStore,
            fields: ['memtotal', 'memused', 'memavailable'],
            fieldTitles: [gettext('Totale'), gettext('Usata'),
                          gettext('Disponibile')],
            unit: 'bytes',
            powerOfTwo: true,
        };

        me.chartCtPanel = {
            xtype: 'proxmoxRRDChart',
            title: gettext('Memoria container'),
            store: me.rrdStore,
            fields: ['ctused', 'ctassigned'],
            fieldTitles: [gettext('Utilizzata'), gettext('Assegnata')],
            unit: 'bytes',
            powerOfTwo: true,
        };

        me.chartPctPanel = {
            xtype: 'proxmoxRRDChart',
            title: gettext('Utilizzo medio container'),
            store: me.rrdStore,
            fields: ['ctused_pct'],
            fieldTitles: [gettext('Utilizzo')],
            unit: 'percent',
        };

        me.grid = Ext.create('Ext.grid.Panel', {
            xtype: 'grid',
            border: false,
            // Regole di contrasto per il testo colorato (solo tema chiaro),
            // definite in PVE.rammanager.
            componentCls: 'prm-readable',
            store: me.store,
            // Nel layout a colonne la griglia non ha flex: altezza esplicita
            // come gli altri pannelli della pagina.
            height: 300,
            // Filtri per colonna: convenzione nativa PVE (plugin gridfilters
            // + filter: { type: ... } nella definizione della colonna).
            plugins: 'gridfilters',
            stateful: true,
            stateId: 'grid-rammanager-plan',
            // Evidenziazione riga con le classi native PVE: una decisione
            // bloccata e' assimilabile a uno stato di errore, una in attesa
            // a un warning. Stessa convenzione di PVE (proxmox-*-row).
            viewConfig: {
                getRowClass: function(rec) {
                    var a = rec.get('action');
                    if (a === 'blocked') {
                        return 'proxmox-invalid-row';
                    }
                    if (a === 'decrease' || a === 'increase') {
                        return 'proxmox-warning-row';
                    }
                    return undefined;
                },
            },
            columns: [
                { text: gettext('VMID'), dataIndex: 'vmid', filter: { type: 'number' }, width: 65 },
                // flex + minWidth: con il solo flex ExtJS assegna lo spazio
                // residuo, che qui era 40 px (tre colonne fisse da 1040 px
                // in un contenitore da 755 px). minWidth assicura una
                // larghezza leggibile; l'overflow produce la scrollbar.
                { text: gettext('Nome'), dataIndex: 'name', filter: { type: 'string' },
                  flex: 1, minWidth: 130,
                  renderer: Ext.htmlEncode },
                { text: gettext('Gruppo'), dataIndex: 'group', filter: { type: 'string' },
                  width: 85,
                  // Pattern nativo PVE (pvemanagerlib.js: 201 colonne
                  // hidden:true): le colonne secondarie sono nascoste per
                  // difetto ma restano riattivabili dal menu intestazione.
                  // La griglia vive in ~765px utili (PVE.node.Config con i
                  // pannelli laterali aperti), quindi 13 colonne visibili
                  // non ci stanno: si privilegiano i dati operativi.
                  hidden: true,
                  renderer: function(v) {
                      return Ext.htmlEncode(v || '-');
                  } },
                { text: gettext('Priorità'), dataIndex: 'priority', filter: { type: 'string' },
                  width: 90,
                  hidden: true,
                  renderer: PVE.rammanager.Utils.priorityRenderer },
                { text: gettext('Modalità'), dataIndex: 'mode', filter: { type: 'string' },
                  width: 85,
                  hidden: true,
                  renderer: PVE.rammanager.Utils.modeRenderer },
                { text: gettext('Assegnata'), dataIndex: 'current_mib',
                  // 80px troncano "1.18 GiB": il valore non era leggibile
                  // (40 celle su 44). 95px lo contengono.
                  width: 95,
                  renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Usata'), dataIndex: 'used_mib', width: 90,
                  renderer: PVE.rammanager.Utils.fmtMib },
                // OOM: numero di terminazioni reali e delta rispetto alla
                // baseline. Il delta in rosso segnala OOM recenti; il solo
                // cumulativo (grande su container vecchi) non e' indicativo.
                { text: gettext('OOM'), dataIndex: 'oom_kill', width: 70,
                  align: 'right',
                  renderer: function(v, meta, rec) {
                      if (v === null || v === undefined) { return '-'; }
                      var out = Ext.htmlEncode(String(v));
                      var d = rec.get('delta_oom_kill');
                      if (d > 0) {
                          out += ' <span class="critical" style="font-weight:bold">' +
                              '(+' + d + ')</span>';
                      }
                      return out;
                  } },
                // sortable:true con sortType numerico: la colonna usa una
                // widgetcolumn (progress bar) che di default NON e'
                // ordinabile, quindi il click sull'intestazione non faceva
                // nulla. L'ordinamento avviene sul campo numerico
                // used_pct_frac, non sul testo visualizzato.
                { text: gettext('%'), dataIndex: 'used_pct_frac', width: 95,
                  tdCls: 'x-progressbar-default-cell',
                  xtype: 'widgetcolumn',
                  sortable: true,
                  sortType: 'asFloat',
                  widget: {
                      xtype: 'pveProgressBar',
                      warningThreshold: 0.8,
                      criticalThreshold: 0.9,
                  } },
                { text: gettext('Azione'), dataIndex: 'action', width: 90,
                  // Ridondante: la riga e' gia' colorata per azione
                  // (proxmox-warning-row / proxmox-invalid-row) e la barra
                  // percentuale mostra la direzione. Nascosta per difetto,
                  // riattivabile dal menu intestazione.
                  hidden: true,
                  renderer: PVE.rammanager.Utils.actionRenderer },
                { text: gettext('Stato'), dataIndex: 'state', width: 85,
                  renderer: function(v, meta, rec) {
                      var U = PVE.rammanager.Utils;
                      var m = U.stateMeta(v);
                      var out = '<span class="' + m.c + '">' + m.t + '</span>';
                      // Per i blocchi da floor mostra i numeri che lo
                      // determinano: senza di essi il motivo resta astratto.
                      if (v === 'blocked_floor' && rec.data.floor_mib) {
                          out += '<br/><span style="font-size:11px">' +
                              gettext('floor') + ' ' + rec.data.floor_mib +
                              ' MiB' +
                              (rec.data.current_mib
                                  ? ' > ' + rec.data.current_mib + ' MiB'
                                  : '') +
                              floorSourceLabel(rec.data.floor_source) +
                              '</span>';
                      }
                      return out;
                  } },
                { text: gettext('Obiettivo'), dataIndex: 'target_mib',
                  width: 80,
                  hidden: true,
                  renderer: function(v, meta, rec) {
                      // Con una proposta mostra la nuova dimensione; senza
                      // proposta il target coincide col limite corrente e la
                      // colonna "Stato" spiega il perche' (D12).
                      if (!v) { return '-'; }
                      return PVE.rammanager.Utils.fmtMib(v);
                  } },
                { text: gettext('Motivo'), dataIndex: 'reason', flex: 2,
                  minWidth: 80,
                  // data-qtip (pattern PVE, pvemanagerlib.js:1948): il
                  // motivo e' spesso piu' lungo della colonna, il tooltip
                  // mostra il testo completo senza perdere informazione.
                  renderer: function(v) {
                      if (!v) { return '-'; }
                      return '<span data-qtip="' + Ext.htmlEncode(v) +
                          '">' + Ext.htmlEncode(v) + '</span>';
                  } },
            ],
            tbar: [
                {
                    text: gettext('Aggiorna'),
                    iconCls: 'fa fa-refresh',
                    handler: function() { me.reload(); },
                },
                {
                    // Azzera la baseline OOM: il contatore riparte da zero
                    // al prossimo ciclo. Gli OOM gia' avvenuti restano nel
                    // cgroup (il kernel non permette di azzerarli), ma non
                    // vengono piu' conteggiati come delta.
                    text: gettext('Azzera OOM'),
                    iconCls: 'fa fa-eraser',
                    itemId: 'resetOomBtn',
                    tooltip: gettext('Azzera il contatore OOM di tutti i '
                        + 'container gestiti. Gli OOM passati restano '
                        + 'registrati dal kernel ma non vengono piu\' '
                        + 'mostrati come delta.'),
                    handler: function() { me.resetOom(); },
                },
                '-',
                {
                    text: gettext('Applica piano'),
                    iconCls: 'fa fa-play',
                    itemId: 'applyBtn',
                    disabled: true,
                    handler: function() { me.applyPlan(); },
                },
                '->',
                {
                    xtype: 'tbtext',
                    itemId: 'planInfo',
                    text: '',
                },
            ],
        });

        Ext.apply(me, {
            // Come PVE.node.Summary: itemcontainer a colonne con i pannelli
            // a piena larghezza, uno sotto l'altro (riassunto -> grafici
            // 2D -> piano). Il selettore timeframe/cf e' il NATIVO
            // proxmoxRRDTypeSelector, nella tbar della card come nel
            // Sommario del nodo.
            tbar: ['->', { xtype: 'proxmoxRRDTypeSelector' }],
            items: [{
                xtype: 'container',
                itemId: 'itemcontainer',
                // layout 'anchor' invece di 'column'.
                //
                // Con 'column' i figli gia' istanziati (me.summaryPanel,
                // me.grid, ...) NON ricevono i `defaults.columnWidth`, perche'
                // defaults si applica solo alla creazione. Risultato: la
                // griglia restava larga quanto il proprio contenuto (~755 px)
                // dentro una card da 981 px, generando una scrollbar
                // orizzontale e tagliando le colonne a destra.
                // Con anchor ogni figlio occupa l'intera larghezza del
                // contenitore e si adatta al resize, come i pannelli impilati
                // di PVE.node.Summary.
                layout: {
                    type: 'anchor',
                    anchor: '100%',
                },
                defaults: {
                    anchor: '100%',
                    padding: 5,
                },
                items: [
                    me.summaryPanel,
                    me.chartHostPanel,
                    me.chartCtPanel,
                    me.chartPctPanel,
                    me.grid,
                ],
            }],
            listeners: {
                // 'activate' non e' un evento di Ext.panel.Panel: la card viene
                // creata da activateCard e resa visibile con 'show'. Carichiamo
                // una sola volta, alla prima visualizzazione realmente avvenuta.
                afterrender: function() { me._maybeLoad(); },
                show: function() { me._maybeLoad(); },
            },
        });

        me.callParent();

        // summaryPanel e' un oggetto di configurazione: il componente
        // effettivo esiste solo dopo callParent(). Risolviamo qui i widget,
        // altrimenti reload() chiamerebbe .down() su un oggetto semplice.
        me.widgets = {
            used: me.down('#used'),
            total: me.down('#total'),
            avail: me.down('#avail'),
            budget: me.down('#budget'),
            reserve: me.down('#reserve'),
            granted: me.down('#granted'),
            reclaimed: me.down('#reclaimed'),
        };
        me.detWidgets = {
            status: me.down('#status'),
            changes: me.down('#changes'),
            budgetreserve: me.down('#budgetreserve'),
            grantreclaim: me.down('#grantreclaim'),
            blocked: me.down('#blocked'),
            node: me.down('#node'),
        };
        me.summaryCmp = me.down('#summary');

        // Come PVE.node.Summary: updateColumns sul contenitore a colonne.
        me.ic = me.down('#itemcontainer') || me;
        var sp = Ext.state.Manager.getProvider();
        me.mon(sp, 'statechange', function(provider, key) {
            if (key === 'summarycolumns') {
                Proxmox.Utils.updateColumns(me.ic);
            }
        });
        me.on('resize', function() { Proxmox.Utils.updateColumns(me.ic); });

        me.on('destroy', function() {
            if (me.rrdStore) {
                me.rrdStore.stopUpdate();
                me.rrdStore.destroy();
                me.rrdStore = null;
            }
        });
    },

    // Carica i dati alla prima visualizzazione effettiva del pannello.
    _maybeLoad: function() {
        var me = this;
        if (me._loaded) {
            return;
        }
        me._loaded = true;
        me.reload();
    },



    reload: function() {
        var me = this;
        me.seq = (me.seq || 0) + 1;
        var seq = me.seq;
        if (me.rrdStore) {
            me.rrdStore.startUpdate();
        }
        Proxmox.Utils.API2Request({
            url: '/api2/extjs/rammanager/plan',
            method: 'GET',
            // Il pannello non ha un body Ext caricato prima di afterrender: usare
            // waitMsgTarget lascerebbe una maschera di caricamento permanente.
            success: function({ result }) {
                if (me.destroyed || seq !== me.seq) { return; }
                var plan = result.data || {};
                var entries = plan.entries || [];
                me.store.loadData(entries.map(function(entry) {
                    var copy = Ext.apply({}, entry);
                    var pct = Number(copy.used_pct);
                    copy.used_pct_frac = isNaN(pct) ? 0 :
                        Math.max(0, Math.min(1, pct / 100));
                    return copy;
                }));

                var s = plan.summary || {};
                var U = PVE.rammanager.Utils;
                var host = plan.host || {};

                var total = host.total || 0;
                var avail = host.available || 0;
                var used = host.used || (total - avail);

                var w = me.widgets;
                var d = me.detWidgets;
                var bar = function(v) {
                    return v === null || v === undefined ? undefined :
                        Math.min(1, Math.max(0, v));
                };
                var pct = function(v) { return (v * 100).toFixed(2) + '%'; };

                // Misure con barra, stesso formato del riepilogo Redis:
                // "64.67% (325.53 GiB di 503.38 GiB)".
                var usedFrac = total > 0 ? used / total : 0;
                var availFrac = total > 0 ? avail / total : 0;
                w.used.updateValue(
                    pct(usedFrac) + ' (' + U.fmtBytes(used) + ' ' +
                        gettext('di') + ' ' + U.fmtBytes(total) + ')',
                    bar(usedFrac));
                w.avail.updateValue(
                    pct(availFrac) + ' (' + U.fmtBytes(avail) + ' ' +
                        gettext('di') + ' ' + U.fmtBytes(total) + ')',
                    bar(availFrac));
                w.total.updateValue(U.fmtBytes(total));

                var budgetFrac = total > 0
                    ? (s.budget_mib * 1048576) / total : 0;
                var reserveFrac = total > 0
                    ? (s.reserve_mib * 1048576) / total : 0;
                w.budget.updateValue(
                    U.fmtMib(s.budget_mib) + ' (' + pct(budgetFrac) + ')',
                    bar(budgetFrac));
                w.reserve.updateValue(
                    U.fmtMib(s.reserve_mib) + ' (' + pct(reserveFrac) + ')',
                    bar(reserveFrac));

                var grantedFrac = s.granted_mib && s.budget_mib
                    ? s.granted_mib / Math.max(1, s.budget_mib) : 0;
                var reclaimedFrac = s.reclaimed_mib && s.granted_mib
                    ? s.reclaimed_mib / Math.max(1, s.granted_mib) : 0;
                w.granted.updateValue(
                    U.fmtMib(s.granted_mib), bar(grantedFrac));
                w.reclaimed.updateValue(
                    U.fmtMib(s.reclaimed_mib), bar(reclaimedFrac));

                var blocked = s.blocked || 0;
                var changes = s.changes || 0;

                // Riga di stato con pallino colorato, come il riepilogo
                // istanze Redis (verde attivo, giallo variazioni in
                // attesa, rosso decisioni bloccate).
                var stCls, stTxt;
                if (blocked > 0) {
                    stCls = 'critical';
                    stTxt = Ext.String.format(
                        gettext('{0} decisioni bloccate'), blocked);
                } else if (changes > 0) {
                    stCls = 'warning';
                    stTxt = Ext.String.format(
                        gettext('{0} variazioni in attesa'), changes);
                } else {
                    stCls = 'good';
                    stTxt = gettext('attivo');
                }
                d.status.updateValue(
                    '<span class="' + stCls + '">\u25CF</span> ' +
                    Ext.htmlEncode(stTxt));
                d.changes.updateValue(String(changes));
                d.budgetreserve.updateValue(
                    U.fmtMib(s.budget_mib) + ' / ' +
                    U.fmtMib(s.reserve_mib));
                d.grantreclaim.updateValue(
                    U.fmtMib(s.granted_mib) + ' / ' +
                    U.fmtMib(s.reclaimed_mib));
                d.blocked.updateValue(
                    blocked > 0
                        ? '<span class="critical">' + blocked + '</span>'
                        : String(blocked));
                d.node.updateValue(plan.nodename || gettext('N/D'));

                // Titolo con uptime del nodo, come "koinium (Uptime: ...)"
                // nel riepilogo Redis.
                if (me.summaryCmp && host.uptime !== undefined &&
                    host.uptime !== null) {
                    me.summaryCmp.setTitle(
                        gettext('Situazione nodo') + ' (' +
                        gettext('Uptime') + ': ' +
                        Proxmox.Utils.render_uptime(host.uptime) + ')');
                }

                me.grid.down('#applyBtn').setDisabled(!changes);
                me.grid.down('#planInfo').setText(
                    Ext.String.format(
                        gettext('{0} variazioni proposte'), changes
                    )
                );
            },
            failure: function(resp) {
                if (me.destroyed || seq !== me.seq) { return; }
                Ext.Msg.alert(gettext('Errore'), resp.htmlStatus);
            },
        });
    },

    // Applica le variazioni reali del piano con UNA chiamata al backend:
    // il piano viene ricalcolato sul server e la RAM applicata in
    // hotplug (apply_memory + verify_memory per ogni container).
    applyPlan: function() {
        var me = this;
        var vmids = [];
        me.store.each(function(rec) {
            var d = rec.getData();
            if ((d.action === 'increase' || d.action === 'decrease') &&
                d.target_mib) {
                vmids.push(d.vmid);
            }
        });
        if (!vmids.length) {
            return;
        }

        PVE.rammanager.Utils.confirm(
            gettext('Conferma'),
            Ext.String.format(
                gettext('Applicare {0} variazioni di memoria?'), vmids.length
            ),
            function(btn) {
                if (btn !== 'yes') {
                    return;
                }
                PVE.rammanager.API.post('/plan/apply', {
                    vmids: vmids.join(','),
                }).then(function(res) {
                    if (me.destroyed) { return; }
                    var errors = (res && res.errors) || [];
                    if (errors.length) {
                        Ext.Msg.alert(gettext('Errori'),
                            errors.join('<br />'));
                    }
                    me.reload();
                }).catch(function(err) {
                    if (me.destroyed) { return; }
                    Ext.Msg.alert(gettext('Errore'),
                        Ext.String.htmlEncode(err.message));
                });
            }
        );
    },
    resetOom: function() {
        var me = this;
        PVE.rammanager.Utils.confirm(
            gettext('Conferma'),
            gettext('Azzerare il contatore OOM di tutti i container? '
                + "Gli OOM gia' avvenuti non verranno piu' conteggiati "
                + 'come delta.'),
            function(btn) {
                if (btn !== 'yes') {
                    return;
                }
                PVE.rammanager.API.post('/oom/reset', {}).then(function(res) {
                    if (me.destroyed) { return; }
                    var n = (res && res.removed) || 0;
                    Ext.Msg.show({
                        title: gettext('OOM azzerato'),
                        msg: Ext.String.format(
                            gettext('Baseline rimossa per {0} container. '
                                + 'I contatori ripartono da zero al '
                                + 'prossimo ciclo.'), n),
                        icon: Ext.Msg.INFO,
                        buttons: Ext.Msg.OK,
                    });
                    me.reload();
                }).catch(function(err) {
                    if (me.destroyed) { return; }
                    Ext.Msg.alert(gettext('Errore'),
                        Ext.String.htmlEncode(err.message));
                });
            });
    },
});

/*
 * Vista GRUPPI.
 */
Ext.define('PVE.rammanager.Groups', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerGroups',

    title: gettext('Gruppi'),
    iconCls: 'fa fa-object-group',
    layout: 'fit',
    border: false,

    initComponent: function() {
        var me = this;

        me.store = Ext.create('Ext.data.Store', {
            fields: [
                'name', 'label', 'quota', 'assigned_mib', 'used_mib',
                'containers', 'over_quota', 'params',
            ],
            proxy: { type: 'memory' },
            sorters: [{ property: 'name', direction: 'ASC' }],
        });

        me.grid = Ext.create('Ext.grid.Panel', {
            xtype: 'grid',
            border: false,
            store: me.store,
            stateful: true,
            stateId: 'grid-rammanager-groups',
            plugins: 'gridfilters',
            columns: [
                { text: gettext('Nome'), dataIndex: 'name', filter: { type: 'string' }, width: 160,
                  // data-qtip: pattern PVE (pvemanagerlib.js:1948) per non
                  // perdere il nome quando la colonna lo tronca.
                  renderer: function(v) {
                      var n = v || '-';
                      return '<span data-qtip="' + Ext.htmlEncode(n) + '">' +
                          Ext.htmlEncode(n) + '</span>';
                  } },
                { text: gettext('Etichetta'), dataIndex: 'label', filter: { type: 'string' },
                  flex: 1, minWidth: 120,
                  renderer: Ext.htmlEncode },
                { text: gettext('Container'), dataIndex: 'containers',
                  width: 100 },
                { text: gettext('Quota'), dataIndex: 'quota', width: 120,
                  renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Assegnata'), dataIndex: 'assigned_mib',
                  width: 120, renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Usata'), dataIndex: 'used_mib', width: 120,
                  renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Stato'), dataIndex: 'over_quota', width: 110,
                  renderer: function(v) {
                      return v
                          ? '<i class="fa fa-fw fa-exclamation-triangle ' +
                            'warning"></i> ' + gettext('Oltre quota')
                          : '<i class="fa fa-fw fa-check good"></i> ' +
                            gettext('OK');
                  } },
            ],
            tbar: [
                {
                    text: gettext('Crea'),
                    iconCls: 'fa fa-plus',
                    handler: function() { me.editGroup(null); },
                },
                {
                    text: gettext('Modifica'),
                    iconCls: 'fa fa-pencil',
                    handler: function() {
                        var sel = me.grid.getSelection();
                        if (sel.length) {
                            me.editGroup(sel[0].getData());
                        }
                    },
                },
                {
                    text: gettext('Elimina'),
                    iconCls: 'fa fa-trash-o',
                    // Pattern PVE (pvemanagerlib.js: dangerous: true):
                    // i pulsanti che distruggono dati sono marcati cosi'
                    // per l'evidenziazione visiva del tema.
                    dangerous: true,
                    handler: function() {
                        var sel = me.grid.getSelection();
                        if (!sel.length) {
                            return;
                        }
                        var name = sel[0].get('name');
                        PVE.rammanager.Utils.confirm(
                            gettext('Conferma'),
                            Ext.String.format(
                                gettext('Eliminare il gruppo "{0}"?'), name
                            ),
                            function(btn) {
                                if (btn !== 'yes') {
                                    return;
                                }
                                Proxmox.Utils.API2Request({
                                    url: '/api2/extjs/rammanager/groups/' + name,
                                    method: 'DELETE',
                                    success: function() {
                                        if (!me.destroyed) { me.reload(); }
                                    },
                                    failure: function(resp) {
                                        if (me.destroyed) { return; }
                                        Ext.Msg.alert(
                                            gettext('Errore'),
                                            resp.htmlStatus
                                        );
                                    },
                                });
                            }
                        );
                    },
                },
                '->',
                {
                    text: gettext('Aggiorna'),
                    iconCls: 'fa fa-refresh',
                    handler: function() { me.reload(); },
                },
            ],
        });

        Ext.apply(me, {
            items: [me.grid],
            listeners: {
                // 'activate' non e' un evento di Ext.panel.Panel: la card viene
                // creata da activateCard e resa visibile con 'show'. Carichiamo
                // una sola volta, alla prima visualizzazione realmente avvenuta.
                afterrender: function() { me._maybeLoad(); },
                show: function() { me._maybeLoad(); },
            },
        });

        me.callParent();
    },

    // Carica i dati alla prima visualizzazione effettiva del pannello.
    _maybeLoad: function() {
        var me = this;
        if (me._loaded) {
            return;
        }
        me._loaded = true;
        me.reload();
    },

    reload: function() {
        var me = this;
        me.seq = (me.seq || 0) + 1;
        var seq = me.seq;
        Proxmox.Utils.API2Request({
            url: '/api2/extjs/rammanager/groups',
            method: 'GET',
            // Il pannello non ha un body Ext caricato prima di afterrender: usare
            // waitMsgTarget lascerebbe una maschera di caricamento permanente.
            success: function({ result }) {
                if (me.destroyed || seq !== me.seq) { return; }
                me.store.loadData(result.data || []);
            },
            failure: function(resp) {
                if (me.destroyed || seq !== me.seq) { return; }
                Ext.Msg.alert(gettext('Errore'), resp.htmlStatus);
            },
        });
    },

    editGroup: function(rec) {
        var me = this;
        var isNew = !rec;

        // Finestra NATIVA Proxmox.window.Edit con campi nativi: il nome e'
        // immutabile in modifica, quindi readOnly invece di un campo
        // separato. La validazione del nome usa `regex` nativo di Ext.
        var win = Ext.create('Proxmox.window.Edit', {
            subject: isNew ? gettext('Gruppo') : gettext('Gruppo') + ' ' + rec.name,
            isCreate: isNew,
            url: '/api2/extjs/rammanager/groups',
            // Il submit nativo NON invoca onGetValues: la sanitizzazione
            // dei valori vive nell'hook ufficiale submitUrl(url, values),
            // che riceve l'oggetto dei valori prima dell'invio.
            submitUrl: function(url, values) {
                ['name', 'label', 'quota', 'target_pct',
                 'tolerance_pct', 'priority'].forEach(function(k) {
                    if (values[k] === '' || values[k] === undefined ||
                        values[k] === null) {
                        delete values[k];
                    }
                });
                if (isNew) { return url; }
                return url + '/' + encodeURIComponent(rec.name);
            },
            apiCallDone: function(success) {
                if (success) { me.reload(); }
            },
            method: isNew ? 'POST' : 'PUT',
            width: 480,
            items: [
                {
                    xtype: 'proxmoxtextfield',
                    name: 'name',
                    fieldLabel: gettext('Nome'),
                    value: rec ? rec.name : '',
                    allowBlank: false,
                    regex: /^[A-Za-z0-9_.-]{1,64}$/,
                    regexText: gettext('Solo lettere, cifre, . _ -'),
                    readOnly: !isNew,
                    submitValue: isNew,
                },
                {
                    xtype: 'proxmoxtextfield',
                    name: 'label',
                    fieldLabel: gettext('Etichetta'),
                    value: rec ? (rec.label || '') : '',
                },
                {
                    xtype: 'proxmoxintegerfield',
                    name: 'quota',
                    fieldLabel: gettext('Quota (MiB)'),
                    minValue: 0,
                    value: rec ? (rec.quota || 0) : 0,
                    emptyText: gettext('0 = nessun limite'),
                },
                {
                    xtype: 'numberfield',
                    name: 'target_pct',
                    fieldLabel: gettext('Target %'),
                    minValue: 5,
                    maxValue: 99,
                    value: rec && rec.params ? rec.params.target_pct : 90,
                },
                {
                    xtype: 'numberfield',
                    name: 'tolerance_pct',
                    fieldLabel: gettext('Tolleranza %'),
                    minValue: 0,
                    maxValue: 20,
                    value: rec && rec.params ? rec.params.tolerance_pct : 3,
                },
                {
                    xtype: 'combo',
                    name: 'priority',
                    fieldLabel: gettext('Priorità'),
                    store: ['critical', 'high', 'normal', 'low'],
                    value: rec && rec.params ? rec.params.priority : 'normal',
                    editable: false,
                },
            ],
        });

        win.show();
    },
});

/*
 * Vista POLITICHE: profili di orchestrazione e priorità disponibili.
 */
Ext.define('PVE.rammanager.Policies', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerPolicies',

    title: gettext('Politiche'),
    iconCls: 'fa fa-balance-scale',
    border: false,
    scrollable: true,
    bodyPadding: 5,
    layout: 'column',
    minWidth: 700,
    defaults: { columnWidth: 1, padding: 5 },

    initComponent: function() {
        var me = this;

        me.profileStore = Ext.create('Ext.data.Store', {
            fields: ['name', 'label', 'values'],
            proxy: { type: 'memory' },
        });

        me.prioStore = Ext.create('Ext.data.Store', {
            fields: ['name', 'label', 'weight'],
            proxy: { type: 'memory' },
        });

        me.profilesGrid = Ext.create('Ext.grid.Panel', {
            xtype: 'grid',
            title: gettext('Profili di orchestrazione'),
            iconCls: 'fa fa-sliders',
            border: false,
            store: me.profileStore,
            stateful: true,
            stateId: 'grid-rammanager-profiles',
            tbar: [
                {
                    text: gettext('Applica profilo'),
                    iconCls: 'fa fa-check',
                    itemId: 'applyProfileBtn',
                    disabled: true,
                    handler: function() { me.applyProfileToGlobal(); },
                },
                '-',
                {
                    xtype: 'tbtext',
                    itemId: 'profileInfo',
                    text: gettext('Seleziona un profilo'),
                },
                '->',
                {
                    text: gettext('Aggiorna'),
                    iconCls: 'fa fa-refresh',
                    handler: function() { me.reload(); },
                },
            ],
            listeners: {
                selectionchange: function(sm, sel) {
                    var btn = me.profilesGrid.down('#applyProfileBtn');
                    var info = me.profilesGrid.down('#profileInfo');
                    var rec = sel && sel[0];
                    if (btn) { btn.setDisabled(!rec); }
                    if (info) {
                        info.setText(rec
                            ? Ext.String.format(
                                gettext('Profilo selezionato: {0}'),
                                rec.get('label'))
                            : gettext('Seleziona un profilo'));
                    }
                },
            },
            columns: [
                { text: gettext('Profilo'), dataIndex: 'label', width: 160,
                  renderer: Ext.htmlEncode },
                { text: gettext('Nome'), dataIndex: 'name', width: 130,
                  renderer: Ext.htmlEncode },
                { text: gettext('Parametri'), dataIndex: 'values', flex: 1,
                  minWidth: 150,
                  renderer: function(v) {
                      if (!v) {
                          return '-';
                      }
                      var out = [];
                      Object.keys(v).sort().forEach(function(k) {
                          out.push(
                              '<b>' + Ext.htmlEncode(k) + '</b>: ' +
                              Ext.htmlEncode(String(v[k]))
                          );
                      });
                      return out.join(' &nbsp; ');
                  } },
            ],
        });

        me.prioGrid = Ext.create('Ext.grid.Panel', {
            xtype: 'grid',
            title: gettext('Priorità'),
            iconCls: 'fa fa-flag',
            border: false,
            store: me.prioStore,
            stateful: true,
            stateId: 'grid-rammanager-priorities',
            columns: [
                { text: gettext('Priorità'), dataIndex: 'label', width: 160,
                  renderer: Ext.htmlEncode },
                { text: gettext('Nome'), dataIndex: 'name', width: 130,
                  renderer: Ext.htmlEncode },
                { text: gettext('Peso'), dataIndex: 'weight', flex: 1,
                  minWidth: 100 },
            ],
        });

        Ext.apply(me, {
            items: [me.profilesGrid, me.prioGrid],
            listeners: {
                // 'activate' non e' un evento di Ext.panel.Panel: la card viene
                // creata da activateCard e resa visibile con 'show'. Carichiamo
                // una sola volta, alla prima visualizzazione realmente avvenuta.
                afterrender: function() { me._maybeLoad(); },
                show: function() { me._maybeLoad(); },
            },
        });

        me.callParent();

        // Come PVE.dc.Summary / PVE.node.Summary: il fattore di colonne
        // segue lo stato utente 'summarycolumns' e il resize del pannello.
        var sp = Ext.state.Manager.getProvider();
        me.mon(sp, 'statechange', function(provider, key) {
            if (key !== 'summarycolumns') { return; }
            Proxmox.Utils.updateColumns(me);
        });
        me.on('resize', function() { Proxmox.Utils.updateColumns(me); });
    },

    // Carica i dati alla prima visualizzazione effettiva del pannello.
    _maybeLoad: function() {
        var me = this;
        if (me._loaded) {
            return;
        }
        me._loaded = true;
        me.reload();
    },

    // Applica il profilo selezionato a un target scelto dall'operatore:
    // configurazione globale, un gruppo, oppure un singolo container.
    // Usa una finestra ExtJS con form nativo (pattern PVE.window.*), non
    // una serie di prompt: il target e i valori restano visibili e
    // verificabili prima della conferma.
    applyProfileToGlobal: function() {
        var me = this;
        var sel = me.profilesGrid.getSelection();
        if (!sel.length) {
            Ext.Msg.alert(gettext('Nessun profilo selezionato'),
                gettext('Selezionare un profilo nella tabella.'));
            return;
        }
        var rec = sel[0];
        var pname = rec.get('name');
        var plabel = rec.get('label');
        var values = rec.get('values') || {};

        var paramList = Object.keys(values).sort().map(function(k) {
            return k + ': ' + values[k];
        }).join(', ');

        var targetStore = Ext.create('Ext.data.Store', {
            fields: ['value', 'text'],
            data: [
                { value: 'global', text: gettext('Configurazione globale') },
                { value: 'group', text: gettext('Gruppo') },
                { value: 'container', text: gettext('Container') },
            ],
        });

        // Finestra NATIVA Proxmox.window.Edit: il target determina il corpo
        // della richiesta, quindi la logica vive nel hook onGetValues.
        var win = Ext.create('Proxmox.window.Edit', {
            subject: Ext.String.format(
                gettext('Applica profilo "{0}"'), plabel),
            url: '/api2/extjs/rammanager/profiles/apply',
            method: 'POST',
            width: 520,
            fieldDefaults: { labelWidth: 150 },
            items: [
                {
                    xtype: 'displayfield',
                    fieldLabel: gettext('Profilo'),
                    value: Ext.htmlEncode(plabel),
                },
                {
                    xtype: 'combo',
                    name: 'target',
                    fieldLabel: gettext('Applica a'),
                    store: targetStore,
                    valueField: 'value',
                    displayField: 'text',
                    value: 'global',
                    editable: false,
                    allowBlank: false,
                    listeners: {
                        change: function(fld, val) {
                            var g = fld.up('form').down('#targetName');
                            var isGlobal = val === 'global';
                            g.setVisible(!isGlobal);
                            g.setDisabled(isGlobal);
                            // Il campo diventa obbligatorio quando serve
                            // (gruppo o container) e valida il formato.
                            g.setAllowBlank(isGlobal);
                            g.regex = val === 'container'
                                ? /^\d+$/ : /^[A-Za-z0-9_.-]{1,64}$/;
                            g.validate();
                        },
                    },
                },
                {
                    xtype: 'proxmoxtextfield',
                    name: 'name',
                    itemId: 'targetName',
                    fieldLabel: gettext('Nome / VMID'),
                    hidden: true,
                    disabled: true,
                    emptyText: gettext('es. scrypt oppure 1012'),
                },
                {
                    xtype: 'displayfield',
                    userCls: '',
                    fieldLabel: gettext('Parametri applicati'),
                    value: paramList,
                },
            ],
            // Il submit nativo NON invoca onGetValues: profilo e target
            // vengono iniettati nell'hook ufficiale submitUrl(url, values).
            submitUrl: function(url, values) {
                var target = values.target || 'global';
                values.profile = pname;
                values.target = target;
                if (target === 'global') {
                    delete values.name;
                } else if (target === 'group') {
                    values.group = values.name;
                    delete values.name;
                } else {
                    values.vmids = values.name;
                    delete values.name;
                }
                return url;
            },
            apiCallDone: function(success) {
                if (!success) { return; }
                Ext.Msg.show({
                    title: gettext('Profilo applicato'),
                    msg: Ext.String.format(
                        gettext('Il profilo "{0}" e stato applicato.'), plabel),
                    buttons: Ext.Msg.OK,
                    icon: Ext.Msg.INFO,
                });
                me.reload();
            },
        });

        win.show();
    },

    reload: function() {
        var me = this;
        me.seq = (me.seq || 0) + 1;
        var seq = me.seq;
        Proxmox.Utils.API2Request({
            url: '/api2/extjs/rammanager/profiles',
            method: 'GET',
            // Il pannello non ha un body Ext caricato prima di afterrender: usare
            // waitMsgTarget lascerebbe una maschera di caricamento permanente.
            success: function({ result }) {
                if (me.destroyed || seq !== me.seq) { return; }
                var d = result.data || {};
                me.profileStore.loadData(d.profiles || []);
                me.prioStore.loadData(d.priorities || []);
            },
            failure: function(resp) {
                if (me.destroyed || seq !== me.seq) { return; }
                Ext.Msg.alert(gettext('Errore'), resp.htmlStatus);
            },
        });
    },
});

/*
 * Vista ATTIVITÀ: proposte in attesa di approvazione.
 */
Ext.define('PVE.rammanager.Activity', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerActivity',

    title: gettext('Attività'),
    iconCls: 'fa fa-tasks',
    layout: 'fit',
    border: false,

    initComponent: function() {
        var me = this;

        me.store = Ext.create('Ext.data.Store', {
            fields: [
                'vmid', 'name', 'action', 'old_mib', 'new_mib', 'used_mib',
                'used_pct', 'target_pct', 'priority', 'group', 'reason',
                'proposed_at', 'actor',
            ],
            proxy: { type: 'memory' },
            sorters: [{ property: 'vmid', direction: 'ASC' }],
        });

        me.grid = Ext.create('Ext.grid.Panel', {
            xtype: 'grid',
            border: false,
            store: me.store,
            stateful: true,
            stateId: 'grid-rammanager-activity',
            plugins: 'gridfilters',
            columns: [
                { text: gettext('VMID'), dataIndex: 'vmid', filter: { type: 'number' }, width: 70 },
                { text: gettext('Nome'), dataIndex: 'name', filter: { type: 'string' },
                  flex: 1, minWidth: 130,
                  renderer: Ext.htmlEncode },
                { text: gettext('Azione'), dataIndex: 'action', filter: { type: 'string' }, width: 110,
                  renderer: PVE.rammanager.Utils.actionRenderer },
                { text: gettext('Attuale'), dataIndex: 'old_mib', width: 110,
                  renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Proposta'), dataIndex: 'new_mib', width: 110,
                  renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Priorità'), dataIndex: 'priority', width: 100,
                  renderer: PVE.rammanager.Utils.priorityRenderer },
                { text: gettext('Motivo'), dataIndex: 'reason', flex: 2,
                  minWidth: 160,
                  renderer: Ext.htmlEncode },
            ],
            tbar: [
                {
                    text: gettext('Approva'),
                    iconCls: 'fa fa-check',
                    handler: function() { me.decide('approve'); },
                },
                {
                    text: gettext('Rifiuta'),
                    iconCls: 'fa fa-times',
                    handler: function() { me.decide('reject'); },
                },
                '->',
                {
                    text: gettext('Aggiorna'),
                    iconCls: 'fa fa-refresh',
                    handler: function() { me.reload(); },
                },
            ],
        });

        Ext.apply(me, {
            items: [me.grid],
            listeners: {
                // 'activate' non e' un evento di Ext.panel.Panel: la card viene
                // creata da activateCard e resa visibile con 'show'. Carichiamo
                // una sola volta, alla prima visualizzazione realmente avvenuta.
                afterrender: function() { me._maybeLoad(); },
                show: function() { me._maybeLoad(); },
            },
        });

        me.callParent();
    },

    // Carica i dati alla prima visualizzazione effettiva del pannello.
    _maybeLoad: function() {
        var me = this;
        if (me._loaded) {
            return;
        }
        me._loaded = true;
        me.reload();
    },

    reload: function() {
        var me = this;
        me.seq = (me.seq || 0) + 1;
        var seq = me.seq;
        Proxmox.Utils.API2Request({
            url: '/api2/extjs/rammanager/pending',
            method: 'GET',
            // Il pannello non ha un body Ext caricato prima di afterrender: usare
            // waitMsgTarget lascerebbe una maschera di caricamento permanente.
            success: function({ result }) {
                if (me.destroyed || seq !== me.seq) { return; }
                me.store.loadData(result.data || []);
            },
            failure: function(resp) {
                if (me.destroyed || seq !== me.seq) { return; }
                Ext.Msg.alert(gettext('Errore'), resp.htmlStatus);
            },
        });
    },

    decide: function(what) {
        var me = this;
        var sel = me.grid.getSelection();
        if (!sel.length) {
            return;
        }
        var vmid = sel[0].get('vmid');
        Proxmox.Utils.API2Request({
            url: '/api2/extjs/rammanager/pending/' + vmid,
            method: what === 'approve' ? 'POST' : 'DELETE',
            // Il pannello non ha un body Ext caricato prima di afterrender: usare
            // waitMsgTarget lascerebbe una maschera di caricamento permanente.
            success: function() {
                if (!me.destroyed) { me.reload(); }
            },
            failure: function(resp) {
                if (!me.destroyed) {
                    Ext.Msg.alert(gettext('Errore'), resp.htmlStatus);
                }
            },
        });
    },
});
