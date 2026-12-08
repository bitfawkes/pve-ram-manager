/*
 * RAM Manager - Dettaglio container.
 *
 * Vista dedicata a un singolo container, costruita con gli stessi pattern
 * nativi delle pagine di dettaglio PVE (PVE.node.StatusView):
 *   - pannello informativo con layout 'table' a 2 colonne, altezza fissa,
 *     pmxInfoWidget come default
 *   - grafico proxmoxRRDChart con selettore del periodo nella toolbar
 *   - griglia del solo storico del container
 *
 * L'utente puo' aprire questa vista da:
 *   - doppio clic su una riga della lista Container
 *   - voce del menu contestuale
 *   - URL diretto #v1:0:=node/pve:4:=rammanager-container-1012
 */
Ext.define('PVE.rammanager.ContainerDetail', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerContainerDetail',

    scrollable: true,
    bodyPadding: 5,
    // layout 'anchor' + anchor 100%: il contenitore a colonne (stato,
    // grafico, storico) segue sempre la larghezza della card.
    layout: 'anchor',
    defaults: { anchor: '100%' },

    _maybeLoad: function() {
        var me = this;
        if (me._loaded) { return; }
        me._loaded = true;
        me.load();
    },

    initComponent: function() {
        var me = this;
        me.vmid = me.vmid || (me.pveSelNode && me.pveSelNode.data.vmid);

        me.infoStore = Ext.create('Ext.data.Store', {
            fields: ['vmid', 'name', 'node', 'status', 'mode', 'enabled',
                     'max_mib', 'used_mib', 'used_pct', 'target_pct',
                     'tolerance_pct', 'state', 'group', 'priority',
                     'min_memory', 'max_memory'],
            proxy: { type: 'memory' },
        });

        me.histStore = Ext.create('Ext.data.Store', {
            fields: ['time_iso', 'mode', 'action', 'old_mib', 'new_mib',
                     'used_mib', 'used_pct', 'used_pct_frac', 'target_pct', 'reason',
                     'result', 'error'],
            proxy: { type: 'memory' },
            sorters: [{ property: 'time_iso', direction: 'DESC' }],
        });

        // Stesso layout di PVE.node.StatusView.
        me.statusPanel = {
            xtype: 'panel',
            title: gettext('Stato'),
            height: 350,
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
                { itemId: 'ctname', title: gettext('Container'),
                  iconCls: 'fa fa-fw fa-cube', printBar: false },
                { itemId: 'ctstatus', title: gettext('Stato'),
                  iconCls: 'fa fa-fw fa-power-off', printBar: false },
                { itemId: 'ctnode', title: gettext('Nodo'),
                  iconCls: 'fa fa-fw fa-building', printBar: false },
                { itemId: 'ctgroup', title: gettext('Gruppo'),
                  iconCls: 'fa fa-fw fa-object-group', printBar: false },
                { itemId: 'ctpriority', title: gettext('Priorità'),
                  iconCls: 'fa fa-fw fa-flag', printBar: false },
                { itemId: 'ctmode', title: gettext('Modalità'),
                  iconCls: 'fa fa-fw fa-sliders', printBar: false },
                { itemId: 'ctassigned', title: gettext('RAM assegnata'),
                  iconCls: 'fa fa-fw pmx-itype-icon-memory pmx-icon',
                  printBar: true },
                { itemId: 'ctused', title: gettext('RAM utilizzata'),
                  iconCls: 'fa fa-fw fa-chart-pie', printBar: true },
                { itemId: 'cttarget', title: gettext('Target'),
                  iconCls: 'fa fa-fw fa-crosshairs', printBar: false },
                { itemId: 'cttol', title: gettext('Tolleranza'),
                  iconCls: 'fa fa-fw fa-arrows-h', printBar: false },
                { itemId: 'ctmin', title: gettext('Minimo'),
                  iconCls: 'fa fa-fw fa-arrow-down', printBar: false },
                { itemId: 'ctmax', title: gettext('Massimo'),
                  iconCls: 'fa fa-fw fa-arrow-up', printBar: false },
                { itemId: 'ctstate', title: gettext('Orchestrazione'),
                  iconCls: 'fa fa-fw fa-cogs', printBar: false },
            ],
        };

        var rrdStore = Ext.create('Proxmox.data.RRDStore', {
            rrdurl: '/api2/json/rammanager/rrddata',
            model: 'rammanager-rrd',
            interval: 30000,
        });
        me.rrdStore = rrdStore;

        // Grafico NATIVO inserito direttamente in itemcontainer, come i
        // proxmoxRRDChart del Sommario del nodo: timeframe/cf pilotati dal
        // selettore nativo nella tbar della card.
        me.chartPanel = {
            xtype: 'proxmoxRRDChart',
            title: gettext('Andamento RAM'),
            store: rrdStore,
            fields: ['ctused', 'ctassigned'],
            fieldTitles: [gettext('Utilizzata'), gettext('Assegnata')],
            colors: ['#94ae0a', '#115fa6'],
            unit: 'bytes',
            powerOfTwo: true,
        };

        me.historyGrid = {
            xtype: 'grid',
            title: gettext('Storico regolazioni'),
            iconCls: 'fa fa-history',
            border: false,
            height: 300,
            store: me.histStore,
            stateful: true,
            stateId: 'grid-rammanager-ct-history',
            plugins: 'gridfilters',
            columns: [
                { text: gettext('Data e ora'), dataIndex: 'time_iso',
                  width: 145, filter: { type: 'string' } },
                { text: gettext('Modalità'), dataIndex: 'mode', width: 110,
                  filter: { type: 'string' } },
                { text: gettext('Azione'), dataIndex: 'action', width: 100,
                  filter: { type: 'string' },
                  renderer: PVE.rammanager.Utils.actionRenderer },
                { text: gettext('RAM precedente'), dataIndex: 'old_mib',
                  width: 120, renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('RAM nuova'), dataIndex: 'new_mib',
                  width: 110, renderer: PVE.rammanager.Utils.fmtMib },
                { text: gettext('Utilizzo'), dataIndex: 'used_pct_frac',
                  width: 150, tdCls: 'x-progressbar-default-cell',
                  xtype: 'widgetcolumn',
                  widget: {
                      xtype: 'pveProgressBar',
                      warningThreshold: 0.8,
                      criticalThreshold: 0.9,
                  } },
                { text: gettext('Esito'), dataIndex: 'result', width: 100,
                  filter: { type: 'string' } },
                { text: gettext('Motivo'), dataIndex: 'reason', flex: 1,
                  renderer: function(v) {
                      return Ext.htmlEncode(v || '-');
                  } },
            ],
        };

        Ext.apply(me, {
            tbar: [
                {
                    text: gettext('Configura'),
                    iconCls: 'fa fa-pencil',
                    handler: function() {
                        // La card Container viene DISTRUTTA quando il
                        // dettaglio e' attivo (activateCard fa remove(…,
                        // true)): la query globale 'pveRamManagerPanel'
                        // restituirebbe null. Si apre quindi la finestra
                        // nativa di configurazione direttamente sul vmid.
                        var p = me._params || {};
                        pveRamManagerConfigWindow(
                            gettext('Container') + ' ' + me.vmid,
                            {
                                target_pct: p.target_pct,
                                tolerance_pct: p.tolerance_pct,
                                poll_interval: p.poll_interval,
                                stability_samples: p.stability_samples,
                                min_interval: p.min_interval,
                                max_increase_pct: p.max_increase_pct,
                                max_decrease_pct: p.max_decrease_pct,
                                min_memory: p.min_memory,
                                max_memory: p.max_memory,
                                host_reserve: p.host_reserve,
                            },
                            {
                                loadUrl: '/api2/extjs/rammanager/containers/' +
                                    me.vmid,
                                submitUrl: '/api2/extjs/rammanager/containers/' +
                                    me.vmid,
                                onSaved: function() { me.load(); },
                            });
                    },
                },
                {
                    text: gettext('Ripristina valori globali'),
                    iconCls: 'fa fa-undo',
                    handler: function() { me.reset(); },
                },
                '-',
                {
                    text: gettext('Aggiorna'),
                    iconCls: 'fa fa-refresh',
                    handler: function() { me.load(); },
                },
                '->',
                // Selettore timeframe/cf NATIVO del Sommario PVE, come
                // nella tbar della card di PVE.node.Summary.
                { xtype: 'proxmoxRRDTypeSelector' },
            ],
            items: [{
                xtype: 'container',
                layout: 'column',
                minWidth: 700,
                defaults: { padding: 5, columnWidth: 1 },
                items: [me.statusPanel, me.chartPanel, me.historyGrid],
            }],
            listeners: {
                afterrender: function() { me._maybeLoad(); },
                show: function() { me._maybeLoad(); }
            },
        });

        me.callParent();

        me.on('destroy', function() {
            if (me.rrdStore) {
                me.rrdStore.stopUpdate();
                me.rrdStore.destroy();
                me.rrdStore = null;
            }
        });
    },

    load: function() {
        var me = this;
        if (!me.vmid) { return; }
        me.seq = (me.seq || 0) + 1;
        var seq = me.seq;
        var U = PVE.rammanager.Utils;

        // /containers/{vmid} restituisce { params, source, override,
        // controller, managed } ma NON i campi derivati (max_mib, used_mib,
        // status, node, name): quelli arrivano da /containers (lista).
        // Interroghiamo la lista filtrandola, che e' l'unica fonte completa.
        return Promise.all([
            PVE.rammanager.API.get('/containers?vmid=' + me.vmid),
            PVE.rammanager.API.get('/history?vmid=' + me.vmid + '&limit=200'),
        ]).then(function(res) {
            if (me.destroyed || seq !== me.seq) { return; }
            var list = res[0] || [];
            // Il container non e' piu' presente (distrutto durante la
            // visualizzazione): nessun valore predefinito mostrato come
            // reale; usciamo con un messaggio e senza aggiornare widget.
            if (!list.length) {
                me.setTitle(Ext.String.format(
                    gettext('Container {0}'), me.vmid));
                return;
            }
            var d = list[0];
            var p = d.params || {};
            var c = d.controller || {};
            me._params = p;

            me.title = Ext.String.format(
                gettext('Container {0}'), me.vmid) +
                (d.name ? ' (' + d.name + ')' : '');

            me.down('#ctname').updateValue(
                d.name || ('CT ' + me.vmid));
            me.down('#ctstatus').updateValue(
                d.status === 'running' ? gettext('attivo')
                    : gettext('fermo'));
            me.down('#ctnode').updateValue(d.node || '');
            me.down('#ctgroup').updateValue(
                p.group || gettext('nessuno'));
            me.down('#ctpriority').updateValue(
                PVE.rammanager.Utils.priorityRenderer(p.priority)
                    .replace(/<[^>]*>/g, '') || '');
            me.down('#ctmode').updateValue(
                PVE.rammanager.Utils.modeRenderer(p.mode)
                    .replace(/<[^>]*>/g, '') || '');

            var maxMib = d.max_mib || 0;
            var usedMib = d.used_mib || 0;
            var usedPct = d.used_pct;
            me.down('#ctassigned').updateValue(
                PVE.rammanager.Utils.fmtMib(maxMib),
                p.max_memory ? Math.min(1, maxMib / p.max_memory) : 0);
            me.down('#ctused').updateValue(
                PVE.rammanager.Utils.fmtMib(usedMib),
                (usedPct !== undefined && usedPct !== null)
                    ? Math.min(1, usedPct / 100) : 0);
            me.down('#cttarget').updateValue(
                (p.target_pct || 0) + ' %');
            me.down('#cttol').updateValue(
                '\u00B1 ' + (p.tolerance_pct || 0) + ' %');
            me.down('#ctmin').updateValue(
                PVE.rammanager.Utils.fmtMib(p.min_memory));
            me.down('#ctmax').updateValue(
                p.max_memory ? PVE.rammanager.Utils.fmtMib(p.max_memory)
                    : gettext('illimitata'));
            me.down('#ctstate').updateValue(
                PVE.rammanager.Utils.stateMeta(c.state).t);

            me.histStore.loadData((res[1] || []).map(function(entry) {
                var copy = Ext.apply({}, entry);
                var pct = Number(copy.used_pct);
                copy.used_pct_frac = isNaN(pct) ? 0 :
                    Math.max(0, Math.min(1, pct / 100));
                return copy;
            }));
            if (me.rrdStore) { me.rrdStore.startUpdate(); }
        }).catch(function(err) {
            if (me.destroyed || seq !== me.seq) { return; }
            Ext.Msg.alert(gettext('Errore'), err.message);
        });
    },

    reset: function() {
        var me = this;
        PVE.rammanager.Utils.confirm(
            gettext('Conferma'),
            Ext.String.format(
                gettext('Ripristinare i valori globali per il container {0}?'),
                me.vmid),
            function(btn) {
                if (btn !== 'yes') { return; }
                PVE.rammanager.API.del('/containers/' + me.vmid).then(
                    function() { me.load(); },
                    function(err) {
                        Ext.Msg.alert(gettext('Errore'), err.message);
                    });
            });
    },
});
