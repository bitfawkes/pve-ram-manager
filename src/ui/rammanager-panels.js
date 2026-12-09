/*
 * RAM Manager - Configurazione globale e Storico.
 * La Panoramica (stile Sommario Datacenter) e' in rammanager-overview.js.
 */

// ---------------------------------------------------------------------------
// Componente: Configurazione globale (pagina intera)
// ---------------------------------------------------------------------------
Ext.define('PVE.rammanager.Settings', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerSettings',

    title: gettext('Configurazione globale'),
    iconCls: 'fa fa-sliders',
    border: false,
    scrollable: true,
    bodyPadding: 5,
    // layout 'anchor' + anchor 100%: itemcontainer (form + pannello
    // efficacia) segue la larghezza della card; altezza naturale con
    // card scrollabile (pattern PVE).
    layout: 'anchor',
    defaults: { anchor: '100%' },

    initComponent: function() {
        var me = this;
        me._loaded = false;

        // ---------------- Form nativo ----------------
        me.form = Ext.create('Ext.form.Panel', {
            xtype: 'form',
            border: false,
            bodyPadding: 5,
            defaults: { anchor: '100%' },
            items: [
                {
                    xtype: 'fieldset',
                    title: gettext('Modalità operativa'),
                    margin: '0 0 10 0',
                    defaults: { anchor: '100%', labelWidth: 260 },
                    items: [
                        {
                            xtype: 'combo',
                            name: 'mode',
                            fieldLabel: gettext('Modalità predefinita'),
                            queryMode: 'local',
                            editable: false,
                            triggerAction: 'all',
                            value: 'disabled',
                            store: [
                                ['disabled', gettext('Disabilitato')],
                                ['monitor', gettext('Monitoraggio')],
                                ['approval', gettext('Approvazione manuale')],
                                ['automatic', gettext('Automatico')],
                            ],
                            listeners: {
                                change: function(f, v) { me.updateHint(); },
                            },
                        },
                        {
                            xtype: 'combo',
                            name: 'profile',
                            fieldLabel: gettext('Profilo di orchestrazione'),
                            queryMode: 'local',
                            editable: false,
                            triggerAction: 'all',
                            value: 'balanced',
                            store: me.profileStore = Ext.create('Ext.data.Store', {
                                fields: ['name', 'label'],
                                proxy: { type: 'memory' },
                            }),
                            displayField: 'label',
                            valueField: 'name',
                            listeners: {
                                change: function() { me.applyProfile(); },
                            },
                        },
                        {
                            xtype: 'displayfield',
                            itemId: 'profileHint',
                            fieldLabel: '',
                            labelSeparator: '',
                            value: '',
                        },
                    ],
                },
                {
                    xtype: 'fieldset',
                    title: gettext('Regolazione'),
                    margin: '0 0 10 0',
                    defaults: { anchor: '100%', labelWidth: 260 },
                    items: [
                        { xtype: 'numberfield', name: 'target_pct',
                          fieldLabel: gettext('Target RAM (%)'),
                          minValue: 5, maxValue: 99, decimalPrecision: 2,
                          allowBlank: false },
                        { xtype: 'numberfield', name: 'tolerance_pct',
                          fieldLabel: gettext('Tolleranza (± punti %)'),
                          minValue: 0, maxValue: 20, decimalPrecision: 2,
                          allowBlank: false },
                        { xtype: 'proxmoxintegerfield', name: 'poll_interval',
                          fieldLabel: gettext('Intervallo monitoraggio (s)'),
                          minValue: 1, maxValue: 60 },
                        { xtype: 'proxmoxintegerfield', name: 'stability_samples',
                          fieldLabel: gettext('Campioni stabili richiesti'),
                          minValue: 3, maxValue: 600 },
                        { xtype: 'proxmoxintegerfield', name: 'min_interval',
                          fieldLabel: gettext('Intervallo minimo tra modifiche (s)'),
                          minValue: 0 },
                        {
                            xtype: 'combo',
                            name: 'metric',
                            fieldLabel: gettext('Metrica di consumo'),
                            queryMode: 'local',
                            editable: false,
                            triggerAction: 'all',
                            store: [
                                ['current',
                                 gettext('Totale cgroup (current)')],
                                ['anon',
                                 gettext('Memoria anonima (anon)')],
                            ],
                        },
                    ],
                },
                {
                    xtype: 'fieldset',
                    title: gettext('Limiti di sicurezza'),
                    margin: '0 0 10 0',
                    defaults: { anchor: '100%', labelWidth: 260 },
                    items: [
                        { xtype: 'numberfield', name: 'max_increase_pct',
                          fieldLabel: gettext('Aumento massimo per ciclo (%)'),
                          minValue: 1, maxValue: 100, decimalPrecision: 2 },
                        { xtype: 'numberfield', name: 'max_decrease_pct',
                          fieldLabel: gettext('Riduzione massima per ciclo (%)'),
                          minValue: 1, maxValue: 100, decimalPrecision: 2 },
                        { xtype: 'proxmoxintegerfield', name: 'min_memory',
                          fieldLabel: gettext('RAM minima (MiB, 0 = nessun floor)'), minValue: 0 },
                        { xtype: 'proxmoxintegerfield', name: 'max_memory',
                          fieldLabel: gettext('RAM massima (MiB, 0 = illimitata)'),
                          minValue: 0 },
                        { xtype: 'proxmoxintegerfield', name: 'host_reserve',
                          fieldLabel: gettext('Riserva RAM host (MiB)'),
                          minValue: 0 },
                    ],
                },
            ],
        });

        // ---------------- Pannello informativo (valori effettivi) ----------------
        var info = function(cfg) {
            return Ext.apply({
                xtype: 'pmxInfoWidget',
                padding: '2 15',
                printBar: false,
            }, cfg);
        };

        me.effPanel = {
            xtype: 'panel',
            title: gettext('Stato effettivo'),
            iconCls: 'fa fa-info-circle',
            minHeight: 220,
            bodyPadding: 10,
            layout: { type: 'vbox', align: 'stretch' },
            defaults: { margin: '0 0 2 0' },
            items: [
                info({ itemId: 'effMode',
                       title: gettext('Modalità'),
                       iconCls: 'fa fa-fw fa-cogs' }),
                info({ itemId: 'effProfile',
                       title: gettext('Profilo'),
                       iconCls: 'fa fa-fw fa-sliders' }),
                info({ itemId: 'effTarget',
                       title: gettext('Target / tolleranza'),
                       iconCls: 'fa fa-fw fa-crosshairs' }),
                info({ itemId: 'effHost',
                       title: gettext('RAM host'),
                       iconCls: 'fa fa-fw pmx-itype-icon-memory pmx-icon' }),
                info({ itemId: 'effManaged',
                       title: gettext('Container gestiti'),
                       iconCls: 'fa fa-fw fa-cubes' }),
            ],
        };

        me.itemcontainer = {
            xtype: 'container',
            itemId: 'itemcontainer',
            layout: 'column',
            minWidth: 700,
            defaults: { minHeight: 360, padding: 5 },
            items: [
                Ext.apply(me.form, { columnWidth: 0.6, minWidth: 420 }),
                Ext.apply(me.effPanel, { columnWidth: 0.4, minWidth: 320 }),
            ],
        };

        me.tbar = [
            '->',
            {
                text: gettext('Ricarica'),
                iconCls: 'fa fa-refresh',
                handler: function() { me.reload(); },
            },
            {
                text: gettext('Ripristina predefiniti'),
                iconCls: 'fa fa-undo',
                handler: function() { me.resetDefaults(); },
            },
            {
                text: gettext('Salva'),
                iconCls: 'fa fa-check',
                itemId: 'saveBtn',
                disabled: true,
                handler: function() { me.save(); },
            },
        ];

        Ext.apply(me, {
            items: [me.itemcontainer],
            listeners: {
                afterrender: function() { me._maybeLoad(); },
                show: function() { me._maybeLoad(); },
            },
        });

        me.callParent();

        // abilita "Salva" solo se il form e' stato modificato
        me.form.on('dirtychange', function(f, dirty) {
            var b = me.down('#saveBtn');
            if (b) { b.setDisabled(!dirty); }
        });
    },

    _maybeLoad: function() {
        var me = this;
        if (me._loaded) { return; }
        me._loaded = true;
        me.loadProfiles();
        me.reload();
    },

    // Elenco profili dal backend (nessun elenco hardcoded).
    loadProfiles: function() {
        var me = this;
        return PVE.rammanager.API.get('/profiles').then(function(res) {
            // La risposta puo' arrivare dopo la distruzione del pannello:
            // store e riferimenti interni non sono piu' validi.
            if (me.destroyed || !me.profileStore) { return; }
            var list = (res && res.profiles) || [];
            me.profileStore.loadData(list);
            me._profiles = {};
            list.forEach(function(p) { me._profiles[p.name] = p; });
        }).catch(function() { /* non bloccante */ });
    },

    // Applica i valori del profilo selezionato ai campi del form.
    // Non salva: l'amministratore puo' rivedere e correggere prima.
    applyProfile: function() {
        var me = this;
        var name = me.form.getForm().findField('profile').getValue();
        var p = me._profiles && me._profiles[name];
        if (!p || !p.values) { return; }

        var form = me.form.getForm();
        Object.keys(p.values).forEach(function(k) {
            var f = form.findField(k);
            if (f) { f.setValue(p.values[k]); }
        });
        me.updateHint();
    },

    updateHint: function() {
        var me = this;
        var f = me.form.getForm().findField('profile');
        var p = me._profiles && me._profiles[f.getValue()];
        var hint = me.form.down('#profileHint');
        if (!hint) { return; }
        if (!p) {
            hint.setValue('');
            return;
        }
        var parts = [];
        Object.keys(p.values || {}).sort().forEach(function(k) {
            parts.push('<b>' + Ext.htmlEncode(k) + '</b>: ' +
                Ext.htmlEncode(String(p.values[k])));
        });
        hint.setValue(parts.join(' &nbsp; '));
    },

    reload: function() {
        var me = this;
        me.reloadSeq = (me.reloadSeq || 0) + 1;
        var seq = me.reloadSeq;
        return PVE.rammanager.API.get('/config').then(function(cfg) {
            if (me.destroyed || seq !== me.reloadSeq) { return; }
            me._cfg = cfg || {};
            me.setValues(me._cfg);
            me.updateEffective(me._cfg);
        }).catch(function(err) {
            if (me.destroyed || seq !== me.reloadSeq) { return; }
            Ext.Msg.alert(gettext('Errore'),
                Ext.String.htmlEncode(err.message));
        });
    },

    setValues: function(cfg) {
        var me = this;
        var g = cfg.global || {};
        ['mode', 'profile', 'target_pct', 'tolerance_pct', 'poll_interval',
         'stability_samples', 'min_interval', 'max_increase_pct',
         'max_decrease_pct', 'min_memory', 'max_memory', 'host_reserve',
         'metric'].forEach(function(k) {
            var f = me.form.getForm().findField(k);
            if (f && g[k] !== undefined) { f.setValue(g[k]); }
        });
        var lim = cfg.limits || {};
        ['target_pct', 'tolerance_pct', 'poll_interval',
         'stability_samples', 'min_interval', 'max_increase_pct',
         'max_decrease_pct', 'min_memory', 'max_memory', 'host_reserve']
            .forEach(function(k) {
                var f = me.form.getForm().findField(k);
                if (f && lim[k]) {
                    f.setMinValue(lim[k][0]);
                    f.setMaxValue(lim[k][1]);
                }
            });
        // Ext.form.Basic non ha clearDirty(): si resetta il flag di dirty
        // sul record del form, che e' il meccanismo usato da ExtJS.
        var rec = me.form.getForm().getRecord();
        if (rec && rec.commit) {
            rec.commit();
        }
        var saveBtn = me.down('#saveBtn');
        if (saveBtn) { saveBtn.setDisabled(true); }
        me.updateHint();
    },

    updateEffective: function(cfg) {
        var me = this;
        var U = PVE.rammanager.Utils;
        var g = cfg.global || {};
        var host = cfg.host || {};
        var nodename = cfg.nodename || Proxmox.NodeName || '';

        me.down('#effMode').updateValue(
            U.modeMeta(g.mode || 'disabled').t);

        var pname = g.profile || 'balanced';
        var prof = me._profiles && me._profiles[pname];
        me.down('#effProfile').updateValue(prof ? prof.label : pname);

        me.down('#effTarget').updateValue(
            (g.target_pct || '-') + ' % ± ' + (g.tolerance_pct || '-') + ' %');

        var total = host.total || 0;
        var avail = host.available || 0;
        me.down('#effHost').updateValue(
            total ? U.fmtBytes(total - avail) + ' / ' + U.fmtBytes(total) : 'N/D',
            total ? (total - avail) / total : 0);

        var conts = cfg.containers || {};
        var vmid_list = Object.keys(conts);
        var managed = vmid_list.filter(function(v) {
            return conts[v].enabled;
        }).length;
        me.down('#effManaged').updateValue(
            managed + ' / ' + vmid_list.length +
            (nodename ? ' (' + nodename + ')' : ''));
    },

    resetDefaults: function() {
        var me = this;
        PVE.rammanager.Utils.confirm(
            gettext('Ripristina predefiniti'),
            gettext('Riportare tutti i parametri globali ai valori ' +
                    'predefiniti? Le configurazioni individuali non ' +
                    'vengono toccate.'),
            function(btn) {
                if (btn !== 'yes') { return; }
                var d = {
                    mode: 'disabled', profile: 'balanced', target_pct: 90,
                    tolerance_pct: 3, poll_interval: 1, stability_samples: 3,
                    min_interval: 60, max_increase_pct: 10,
                    max_decrease_pct: 10, min_memory: 512, max_memory: 0,
                    host_reserve: 4096, metric: 'current',
                };
                me.form.getForm().setValues(d);
                // Persiste subito i predefiniti: altrimenti il pulsante
                // mostrava valori ripristinati senza salvarli davvero.
                me.save();
            }
        );
    },

    save: function() {
        var me = this;
        var form = me.form.getForm();
        if (!form.isValid()) {
            Ext.Msg.alert(gettext('Configurazione non valida'),
                gettext('Controllare i valori evidenziati.'));
            return;
        }
        var out = {};
        Ext.Object.each(form.getValues(), function(k, v) {
            out[k] = (k === 'metric' || k === 'mode' || k === 'profile')
                ? v : Number(v);
        });
        me.saveSeq = (me.saveSeq || 0) + 1;
        var saveSeq = me.saveSeq;
        PVE.rammanager.API.put('/config', out).then(function() {
            if (me.destroyed || saveSeq !== me.saveSeq) { return; }
            Ext.Msg.show({
                title: gettext('Configurazione salvata'),
                msg: gettext('Le modifiche saranno applicate dal controller ' +
                    'al prossimo ciclo, senza riavviare i container.'),
                buttons: Ext.Msg.OK,
                icon: Ext.Msg.INFO,
            });
            me.reload();
        }).catch(function(err) {
            Ext.Msg.alert(gettext('Errore'),
                Ext.String.htmlEncode(err.message));
        });
    },
});

// ---------------------------------------------------------------------------
// Componente: Storico (pagina intera)
// ---------------------------------------------------------------------------
Ext.define('PVE.rammanager.History', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerHistory',

    border: false,
    layout: 'fit',

    initComponent: function() {
        var me = this;

        me.vmid = me.vmid || (me.pveSelNode && me.pveSelNode.data.vmid);

        me.store = Ext.create('Ext.data.Store', {
            fields: ['time_iso', 'vmid', 'mode', 'action', 'old_mib',
                     'new_mib', 'used_mib', 'used_pct', 'target_pct',
                     'reason', 'result', 'error', 'actor'],
        });

        me.vmidField = Ext.create('Ext.form.field.Number', {
            emptyText: gettext('tutti'),
            width: 110,
            listeners: {
                specialkey: function(f, e) {
                    if (e.getKey() === e.ENTER) { me.reload(); }
                },
            },
        });

        me.items = [{
            xtype: 'grid',
            border: false,
            store: me.store,
            dockedItems: [{
                xtype: 'toolbar',
                items: [
                    gettext('Container:'), me.vmidField,
                    { text: gettext('Filtra'),
                      iconCls: 'fa fa-filter',
                      handler: function() { me.reload(); } },
                    '-',
                    { text: gettext('Aggiorna'),
                      iconCls: 'fa fa-refresh',
                      handler: function() { me.reload(); } },
                ],
            }],
            columns: [
                { text: gettext('Data e ora'), dataIndex: 'time_iso',
                  width: 145 },
                { text: gettext('CT'), dataIndex: 'vmid', width: 70 },
                { text: gettext('Modalita'), dataIndex: 'mode', width: 100 },
                { text: gettext('Azione'), dataIndex: 'action', width: 90 },
                { text: gettext('RAM precedente'), dataIndex: 'old_mib',
                  width: 125,
                  renderer: function(v) {
                      return PVE.rammanager.Utils.fmtMib(v);
                  } },
                { text: gettext('RAM nuova'), dataIndex: 'new_mib', width: 115,
                  renderer: function(v) {
                      return PVE.rammanager.Utils.fmtMib(v);
                  } },
                { text: gettext('RAM usata'), dataIndex: 'used_mib',
                  width: 115,
                  renderer: function(v) {
                      return PVE.rammanager.Utils.fmtMib(v);
                  } },
                { text: gettext('Target'), dataIndex: 'target_pct', width: 75,
                  renderer: function(v) { return v + ' %'; } },
                { text: gettext('Motivo'), dataIndex: 'reason', flex: 1,
                  renderer: function(v) {
                      return Ext.String.htmlEncode(v || '-');
                  } },
                { text: gettext('Esito'), dataIndex: 'result', width: 110,
                  renderer: function(v, meta, rec) {
                      var map = {
                          applied: ['good', gettext('applicata')],
                          simulated: ['warning', gettext('simulata')],
                          proposed: ['warning', gettext('proposta')],
                          rejected: ['warning', gettext('rifiutata')],
                          reset: ['', gettext('ripristinata')],
                          mismatch: ['warning', gettext('disallineata')],
                          error: ['critical', gettext('errore')],
                      };
                      var m = map[v] || ['', v || '-'];
                      var out = '<span class="' + m[0] + '">' + m[1] +
                          '</span>';
                      if (rec.data.error) {
                          out += '<br/><span ' +
                              'style="font-size:11px">' +
                              Ext.String.htmlEncode(rec.data.error) +
                              '</span>';
                      }
                      return out;
                  } },
            ],
        }];

        me.callParent();

        // Se il contesto fornisce un vmid (finestra "Storico container")
        // il filtro parte gia' compilato, come i filtri nativi PVE.
        if (me.vmid) {
            me.vmidField.setValue(me.vmid);
        }
        me.reload();
    },

    reload: function() {
        var me = this;
        me.reloadSeq = (me.reloadSeq || 0) + 1;
        var seq = me.reloadSeq;
        var vmid = me.vmidField.getValue();
        var q = (vmid !== null && vmid !== undefined && vmid !== '')
            ? ('?vmid=' + vmid) : '';
        return PVE.rammanager.API.get('/history' + q).then(function(rows) {
            if (!me.destroyed && seq === me.reloadSeq) {
                me.store.loadData(rows || []);
            }
        }).catch(function(err) {
            if (me.destroyed || seq !== me.reloadSeq) { return; }
            Ext.Msg.alert(gettext('Errore'),
                Ext.String.htmlEncode(err.message));
        });
    },
});
