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
            // Tipi espliciti: con campi 'auto' ExtJS ordina le stringhe in
            // modo alfabetico, quindi "9.5" finiva dopo "84.9" e le colonne
            // numeriche (VMID, RAM, %, Target, Tolleranza) non ordinavano
            // correttamente al click.
            fields: [
                { name: 'vmid', type: 'int' },
                'name', 'node', 'status', 'mode', 'enabled',
                { name: 'max_mib', type: 'int' },
                { name: 'used_mib', type: 'int' },
                { name: 'used_pct', type: 'float' },
                { name: 'target_pct', type: 'float' },
                { name: 'tolerance_pct', type: 'float' },
                // Contatori OOM: cumulativi dal cgroup, con il delta
                // rispetto alla baseline (l'unico dato che dice se gli OOM
                // sono recenti).
                { name: 'oom', type: 'int' },
                { name: 'oom_kill', type: 'int' },
                { name: 'delta_oom', type: 'int' },
                { name: 'delta_oom_kill', type: 'int' },
                'state',
                // Necessario perche' ExtJS conservi l'oggetto annidato
                // costruito in renderData: i campi non dichiarati vengono
                // scartati e controller.reason sarebbe sempre undefined.
                { name: 'controller', type: 'auto' },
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
            // Abilita le regole di contrasto del testo colorato definite in
            // PVE.rammanager: agisce solo nel tema chiaro, le icone native
            // restano invariate.
            componentCls: 'prm-readable',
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
                { text: gettext('Stato'), dataIndex: 'status', filter: { type: 'string' }, width: 80,
                  renderer: function(v) {
                      var run = v === 'running';
                      return '<i class="fa fa-fw ' +
                          (run ? 'fa-play-circle good' : 'fa-stop-circle') +
                          '"></i> ' + Ext.htmlEncode(run
                              ? gettext('attivo') : gettext('fermo'));
                  } },
                { text: gettext('Nome'), dataIndex: 'name', filter: { type: 'string' }, width: 125,
                  // Il nome puo' superare la larghezza della colonna (es.
                  // "cyberyen.scrypt" richiede 131px): data-qtip come nel
                  // codice PVE (pvemanagerlib.js:1948), cosi' il tooltip
                  // ExtJS mostra il valore completo.
                  renderer: function(v, meta, rec) {
                      var nome = v || ('CT ' + rec.get('vmid'));
                      return '<span data-qtip="' + Ext.htmlEncode(nome) +
                          '"><i class="fa fa-cube"></i> ' +
                          Ext.htmlEncode(nome) + '</span>';
                  } },
                { text: gettext('VMID'), dataIndex: 'vmid', filter: { type: 'number' }, width: 65 },
                { text: gettext('RAM assegnata'), dataIndex: 'max_mib',
                  width: 95,
                  hidden: true,
                  renderer: function(v) {
                      return PVE.rammanager.Utils.fmtMib(v);
                  } },
                { text: gettext('RAM utilizzata'), dataIndex: 'used_mib',
                  width: 95,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.max_mib) { return '-'; }
                      return PVE.rammanager.Utils.fmtBytes((v || 0) * 1048576);
                  } },
                { text: gettext('Utilizzo'), dataIndex: 'used_pct', width: 75,
                  renderer: function(v, meta, rec) {
                      if (v === null || v === undefined) { return '-'; }
                      // Stessa semantica della griglia di orchestrazione:
                      // dentro la banda target+-tolleranza e' regolare,
                      // sopra e' critico, sotto e' un calo da valutare.
                      var U = PVE.rammanager.Utils;
                      var t = Number(rec.data.target_pct);
                      var tol = Number(rec.data.tolerance_pct);
                      var cls = 'good';
                      if (!isNaN(t) && !isNaN(tol)) {
                          if (Number(v) > t + tol) { cls = 'critical'; }
                          else if (Number(v) < t - tol) { cls = 'warning'; }
                      }
                      return U.text(cls, v + ' %');
                  } },
                { text: gettext('Target'), dataIndex: 'target_pct', width: 65,
                  // Ridondante con "Tolleranza" che riporta gia' la banda
                  // [87.0-93.0]. Nascosta per difetto (pattern PVE
                  // hidden:true), riattivabile dal menu intestazione.
                  hidden: true,
                  renderer: function(v) { return v + ' %'; } },
                { text: gettext('Tolleranza'), dataIndex: 'tolerance_pct',
                  width: 115,
                  // Ridondante con Utilizzo+Target nella pratica
                  // operativa: nascosta per difetto, riattivabile dal menu
                  // intestazione (pattern PVE hidden:true).
                  hidden: true,
                  renderer: function(v, meta, rec) {
                      return PVE.rammanager.Utils.fmtTolerance(
                          v, rec.data.target_pct);
                  } },
                { text: gettext('Modalita'), dataIndex: 'mode', filter: { type: 'string' }, width: 90,
                  hidden: true,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.enabled) {
                          return gettext('non gestito');
                      }
                      return PVE.rammanager.Utils.modeRenderer(v);
                  } },
                // Colonna OOM: mostra il numero di terminazioni reali
                // (`oom_kill`, non gli eventi `oom` che includono i casi
                // senza kill) e, se presente, il delta rispetto alla
                // baseline, cioe' quanti OOM sono avvenuti dall'ultima
                // verifica. Il delta e' evidenziato in rosso perche' e' il
                // solo segnale che indica un problema ATTUALE: il valore
                // cumulativo puo' essere grande ma interamente storico.
                { text: gettext('OOM'), dataIndex: 'oom_kill', width: 95,
                  align: 'right',
                  renderer: function(v, meta, rec) {
                      if (!rec.data.enabled) { return '-'; }
                      if (v === null || v === undefined) { return '-'; }
                      var out = Ext.htmlEncode(String(v));
                      var d = rec.get('delta_oom_kill');
                      if (d > 0) {
                          // Stessa coppia di classi del resto della UI
                          // (nativa + variante leggibile nel tema chiaro),
                          // con il grassetto che evidenzia il delta.
                          out += ' <span class="critical critical-text" ' +
                              'style="font-weight:bold">(+' + d +
                              ')</span>';
                      }
                      return out;
                  } },
                // flex + minWidth: con solo flex:1 ExtJS assegna lo spazio
                // residuo, che in una pagina stretta puo' essere 1 px (la
                // colonna risultava larga 1 pixel e il testo invisibile).
                // minWidth garantisce una larghezza utile e la scrollbar
                // orizzontale copre il caso in cui non ci sia spazio.
                { text: gettext('Monitoraggio'), dataIndex: 'state', flex: 1,
                  minWidth: 130,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.enabled) {
                          return '-';
                      }
                      var U = PVE.rammanager.Utils;
                      var m = U.stateMeta(v);
                      // U.text applica la variante leggibile nel tema
                      // chiaro: senza, il verde/ambra nativo di PVE non
                      // raggiunge il contrasto AA sul testo.
                      var out = U.text(m.c, m.t);
                      // D08: la motivazione (perche' e' protetto/bloccato)
                      // e' mostrata sotto lo stato, come fa PVE per i task.
                      var reason = (rec.data.controller || {}).reason;
                      if (U.isProblem(v) && reason) {
                          out += '<br/><span style="font-size:11px">' +
                              Ext.String.htmlEncode(reason) + '</span>';
                      }
                      return out;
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
                {
                    // Azzera la baseline OOM: il contatore riparte da zero
                    // al prossimo ciclo del controller.
                    text: gettext('Azzera OOM'),
                    iconCls: 'fa fa-eraser',
                    itemId: 'resetOomBtn',
                    tooltip: gettext('Azzera il contatore OOM di tutti i '
                        + 'container gestiti.'),
                    handler: function() { me.resetOom(); },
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
        me.on('afterlayout', function() { me.relayoutGrid(); });        // Prima applicazione: senza questo la griglia resterebbe a
        // columnWidth 0.5 fino al primo resize della finestra, perche'
        // relayoutGrid viene invocato solo dagli eventi.
        me.on('afterrender', function() {
            Ext.defer(function() {
                if (!me.destroyed) { me.fixGridColumnWidth(); }
            }, 0, me);
        });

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

        // GUARDIA DI RIENTRANZA (fix Missione 26).
        //
        // relayoutGrid e' invocato da 'afterlayout'. Al suo interno chiama
        // fixGridColumnWidth(), che a sua volta invoca me.updateLayout():
        // quel relayout riemette 'afterlayout' e il ciclo riparte.
        // Il solo controllo sul delta di altezza non basta, perche' ad ogni
        // giro updateColumnWidth cambia la larghezza dei figli e quindi
        // l'altezza del testo: il delta non scende mai sotto la soglia.
        // Risultato misurato in produzione: "RangeError: Maximum call stack
        // size exceeded" e, dopo la visita a questa pagina, layout corrotto
        // in TUTTE le altre schede della WebGUI.
        //
        // Il flag impedisce la ricorsione: le passate annidate escono subito
        // e il ricalcolo esterno completa il lavoro.
        if (me._inRelayout) { return; }
        me._inRelayout = true;
        try {
            me._relayoutGridImpl();
        } finally {
            me._inRelayout = false;
        }
    },

    _relayoutGridImpl: function() {
        var me = this;

        // Aggiornamento colonne responsive (meccanismo nativo PVE):
        // la card e' il contenitore a colonne, come in PVE.redis.ClusterCard.
        Proxmox.Utils.updateColumnWidth(me);

        // updateColumnWidth assegna 1/factor a TUTTI i figli diretti, quindi
        // su una card larga (>= 1400px) anche la griglia finiva a 0.5: la
        // tabella occupava solo meta' larghezza lasciando il resto vuoto.
        // Stato e Risorse devono continuare ad affiancarsi, la griglia deve
        // invece occupare SEMPRE l'intera riga.
        me.fixGridColumnWidth();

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
            // setHeight su una griglia gia' renderizzata non ridisegna
            // sempre la view: se il cambio avviene mentre i dati arrivano,
            // le righe possono restare non renderizzate finche' un click
            // sull'intestazione non forza un refresh. Si forza qui.
            if (me.grid.getView() && me.grid.getView().getNodes) {
                me.grid.getView().refresh();
            }
        }
    },

    // La griglia Container LXC deve occupare sempre l'intera larghezza della
    // card, indipendentemente da quante colonne il layout a colonne ha
    // calcolato per Stato e Risorse.
    //
    // Proxmox.Utils.updateColumnWidth imposta 1/factor su OGNI figlio
    // diretto: con la card larga >= 1400px factor vale 2, quindi anche la
    // griglia riceveva columnWidth 0.5 e la tabella si fermava a meta'
    // pagina (difetto misurato: card 1534px, griglia 762px).
    //
    // columnCount = factor fa comunque andare a capo la griglia: tenendola
    // a columnWidth 1 essa inizia una nuova riga e la occupa tutta, mentre
    // Stato e Risorse restano affiancati fra loro.
    fixGridColumnWidth: function() {
        var me = this;
        if (!me.grid || me.grid.destroyed) { return; }
        me.grid.columnWidth = 1;
        // Per il layout a colonne la griglia occupa "una colonna": con il
        // columnCount impostato al numero di pannelli in alto, la griglia
        // cade nella riga successiva e la riempie per intero.
        var lay = me.getLayout && me.getLayout();
        if (lay) {
            // Deve essere contata come una colonna piena.
            me.grid.flex = undefined;
        }
        // updateLayout() riemette 'afterlayout', che richiama relayoutGrid():
        // senza questa guardia il ciclo relayoutGrid -> fixGridColumnWidth ->
        // updateLayout non termina (Stack overflow, vedi commento sopra).
        if (me.rendered && !me._inRelayout) {
            me.updateLayout();
        }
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
                    me.load();
                }).catch(function(err) {
                    if (me.destroyed) { return; }
                    Ext.Msg.alert(gettext('Errore'),
                        Ext.String.htmlEncode(err.message));
                });
            });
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
            // D07: un container protetto o bloccato NON e' regolare e deve
            // contare come problema. Solo gli stati di funzionamento ordinario
            // (regular/increase/decrease/waiting/stopped) sono esclusi.
            return PVE.rammanager.Utils.isProblem(s);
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
                oom: r.oom,
                oom_kill: r.oom_kill,
                delta_oom: r.delta_oom,
                delta_oom_kill: r.delta_oom_kill,
                state: c.state,
                // Il renderer della colonna "Monitoraggio" legge
                // controller.reason per mostrare il perche' di uno stato
                // protetto/bloccato. Senza questo campo (assente dai
                // 'fields' dello store) il motivo non veniva mai mostrato.
                controller: {
                    state: c.state,
                    reason: c.reason,
                    floor_mib: c.floor_mib,
                    floor_source: c.floor_source,
                },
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
        // Il secondo argomento (true) e' obbligatorio: senza di esso
        // resumeEvents() scarta gli eventi accumulati invece di rilasciarli,
        // quindi la view non riceve mai 'datachanged'/'refresh' e la griglia
        // resta VUOTA finche' un click sull'intestazione non forza un
        // riordino. Era il motivo per cui l'elenco appariva solo dopo aver
        // ordinato una colonna.
        store.resumeEvents(true);
        // refresh esplicito: se lo store era gia' popolato al primo
        // caricamento e i record sono stati aggiornati in place, ExtJS non
        // ridisegna la view da solo.
        me.refreshGrid();
    },

    // Ridisegna la griglia in modo difensivo.
    //
    // Perche' piu' di un tentativo: al primo caricamento i dati possono
    // arrivare PRIMA che il layout della card abbia assegnato l'altezza
    // definitiva alla griglia. In quella finestra la view ha altezza 0 e
    // non materializza alcuna riga. Un solo refresh immediato non basta
    // in tutti i timing (dipende da quanto e' veloce la risposta API e da
    // quante volte scatta afterlayout), quindi si ripete dopo il ciclo di
    // layout. Non e' un polling: sono due tick e si fermano.
    refreshGrid: function() {
        var me = this;
        var doRefresh = function() {
            if (me.destroyed || !me.grid) { return; }
            var view = me.grid.getView();
            if (view && view.getNodes) {
                view.refresh();
            }
        };
        doRefresh();
        Ext.defer(doRefresh, 50);
        Ext.defer(doRefresh, 250);
    },
});
