/*
 * RAM Manager - WebGUI nativa Proxmox VE (ExtJS 7, stile PVE)
 *
 * Registra una voce "RAM Manager" nel menu datacenter, subito dopo Redis,
 * senza alterare le altre voci. Consuma esclusivamente le API native PVE
 * /api2/json/rammanager: nessun proxy, nessun backend esterno, nessun Python.
 *
 * Sicurezza: nessun container viene abilitato automaticamente. La modalita'
 * AUTOMATICO richiede una conferma esplicita dell'utente.
 */
Ext.ns('PVE.rammanager');

// ---------------------------------------------------------------------------
// Leggibilita' del testo colorato nel tema chiaro
// ---------------------------------------------------------------------------
// Le classi native PVE `good` / `warning` / `critical` sono progettate per le
// ICONE (verificato in ext6-pmx.css: .good{color:#21bf4b}, .warning{color:#fc0}).
// Usate come colore del TESTO su sfondo bianco non raggiungono il rapporto di
// contrasto WCAG AA 4.5:1: misurato nel browser sul tema chiaro reale,
// #21bf4b su #fff da 2.44:1 e #fc0 su #fff da 1.51:1.
//
// Qui si corregge SOLO il testo dentro le griglie del plugin, lasciando
// intatte le icone e ogni altro componente nativo PVE. Le variabili del tema
// non vengono sovrascritte: il foglio si applica ai soli selettori sotto
// `.prm-readable`, classe aggiunta ai contenitori generati dal plugin.
//
// Nel tema scuro il problema non esiste (lo sfondo e' #1a1a1a e gli stessi
// colori superano ampiamente la soglia), quindi la regola e' limitata al tema
// chiaro.
//
// La condizione e' una media query, NON una classe sul body: verificato nel
// DOM reale che il body non riceve alcuna classe di tema, perche' PVE carica
// il tema scuro come foglio di stile separato con
// media="(prefers-color-scheme: dark)" (index.html.tpl:20). Un selettore
// `body:not(.x-dark)` sarebbe sempre vero e scurirebbe anche il tema scuro,
// peggiorandone il contrasto (misurato: da 5.6:1 a 2.8:1).
Ext.util.CSS.createStyleSheet([
    '/* Solo tema chiaro: in quello scuro i colori nativi sono gia\' leggibili. */',
    '@media (prefers-color-scheme: light) {',
    '  .prm-readable .good-text { color: #157a2e; }',
    '  .prm-readable .warning-text { color: #8a6a00; }',
    '  .prm-readable .critical-text { color: #b3261e; }',
    '  .prm-readable .faded-text { color: #5f5f5f; }',
    '}',
].join('\n'), 'prm-readable');

// ---------------------------------------------------------------------------
// Formattazione condivisa
// ---------------------------------------------------------------------------
Ext.define('PVE.rammanager.Utils', {
    singleton: true,

    // Dialog di conferma con bottoni LOCALIZZATI.
    //
    // Ext.Msg.confirm() disegna i pulsanti con le etichette inglesi
    // "Yes"/"No": la traduzione dei pulsanti standard dipende da
    // Ext.MessageBox.OKYESNO, che PVE non sovrascrive in tutte le lingue.
    // Il resto della WebGUI usa Ext.Msg.show con buttonText esplicito
    // (verificato in pvemanagerlib.js: buttonText: { ok: gettext(...) }),
    // quindi si adotta lo stesso pattern per coerenza.
    //
    // Il callback riceve 'yes' o 'no', come Ext.Msg.confirm, cosi' i
    // chiamanti non cambiano logica.
    confirm: function(title, msg, callback) {
        Ext.Msg.show({
            title: title,
            message: msg,
            icon: Ext.Msg.QUESTION,
            buttons: Ext.Msg.YESNO,
            buttonText: { yes: gettext('Si'), no: gettext('No') },
            fn: function(btn) {
                if (callback) { callback(btn); }
            },
        });
        // Ext.Msg e' un singleton: i bottoni delle chiamate precedenti
        // restano nel DOM e il dialog puo' mostrare 4 pulsanti
        // (OK/Si/No/Cancel). Si nascondono quelli non pertinenti per
        // avere esattamente la coppia Si/No come i dialog nativi PVE.
        var win = Ext.Msg.getDialog();
        if (win) {
            win.query('button').forEach(function(b) {
                if (b.text !== gettext('Si') && b.text !== gettext('No')) {
                    b.hide();
                }
            });
        }
    },

    // Delegati al formatter NATIVO PVE (Proxmox.Utils.format_size, unità
    // IEC Ki/Mi/Gi/TiB): nessuna reimplementazione locale della
    // formattazione dimensioni, stesso output del resto della WebGUI.
    fmtBytes: function(bytes) {
        if (bytes === null || bytes === undefined || isNaN(bytes)) {
            return '-';
        }
        return Proxmox.Utils.format_size(Number(bytes));
    },

    fmtMib: function(mib) {
        if (mib === null || mib === undefined || mib === '' ||
            isNaN(Number(mib))) {
            return '-';
        }
        return Proxmox.Utils.format_size(Number(mib) * 1048576);
    },

    // Testo colorato leggibile in entrambi i temi.
    //
    // Emette DUE classi: quella nativa PVE (`good`/`warning`/`critical`/
    // `faded`) mantiene il colore originale del tema, la variante `-text`
    // interviene solo nel tema chiaro per portare il contrasto testo/sfondo
    // oltre la soglia WCAG AA. Le icone native non sono toccate perche' non
    // passano da questo helper.
    //
    // Il valore e' sempre passato da Ext.htmlEncode: i renderer mostrano
    // dati che arrivano dalle API (nomi container, motivi), quindi il testo
    // non va mai inserito grezzo nell'HTML.
    text: function(cls, value) {
        var safe = Ext.htmlEncode(String(value === null ||
                                       value === undefined ? '' : value));
        return '<span class="' + cls + ' ' + cls + '-text">' + safe +
            '</span>';
    },

    fmtTolerance: function(v, target) {
        if (v === null || v === undefined) { return '-'; }
        var lo = Math.max(0, Number(target) - Number(v)).toFixed(1);
        var hi = Math.min(100, Number(target) + Number(v)).toFixed(1);
        // Numeri, ma encode difensivo: il renderer produce HTML.
        return '\u00B1' + Ext.htmlEncode(String(v)) + ' % [' + lo +
            '\u2013' + hi + ']';
    },

    modeMeta: function(v) {
        var map = {
            disabled: { t: gettext('Disabilitato'), c: '' },
            monitor: { t: gettext('Monitoraggio'), c: 'warning' },
            approval: { t: gettext('Approvazione'), c: 'warning' },
            automatic: { t: gettext('Automatico'), c: 'good' },
        };
        return map[v] || map.disabled;
    },

    stateMeta: function(v) {
        var map = {
            regular: { t: gettext('Regolare'), c: 'good' },
            increase: { t: gettext('Aumento'), c: 'warning' },
            decrease: { t: gettext('Riduzione'), c: 'info-blue' },
            evaluating: { t: gettext('Valutazione'), c: 'warning' },
            waiting: { t: gettext('In attesa'), c: 'warning' },
            transition: { t: gettext('Transizione'), c: 'warning' },
            pending: { t: gettext('In approvazione'), c: 'warning' },
            'dry-run': { t: gettext('Simulazione'), c: 'warning' },
            stopped: { t: gettext('Fermo'), c: '' },
            // Stati di protezione: NON sono "regolare". Il colore e' sempre
            // diverso da pmx-ok, cosi' un blocco non puo' apparire verde.
            protected_oom: { t: gettext('Protetto (OOM)'), c: 'warning' },
            protected_policy: { t: gettext('Protetto (policy)'), c: 'warning' },
            blocked_floor: { t: gettext('Bloccato (floor)'), c: 'warning' },
            blocked_policy: { t: gettext('Bloccato (policy)'), c: 'warning' },
            mismatch: { t: gettext('Disallineato'), c: 'warning' },
            error: { t: gettext('Errore'), c: 'critical' },
            // Dati non attendibili: mai mostrato come regolare.
            unknown: { t: gettext('Non verificabile'), c: 'warning' },
        };
        return map[v] || { t: v || gettext('Non verificabile'), c: 'warning' };
    },

    // Uno stato e' un problema da segnalare in dashboard quando non
    // rappresenta un funzionamento ordinario. Le protezioni e i blocchi
    // SONO problemi: l'operatore deve vederli.
    isProblem: function(v) {
        return v === 'error' || v === 'mismatch' || v === 'unknown'
            || v === 'protected_oom' || v === 'protected_policy'
            || v === 'blocked_floor' || v === 'blocked_policy';
    },

    // Uno stato e' una protezione di sicurezza (non un errore tecnico ma
    // una condizione che impedisce la regolazione).
    isProtected: function(v) {
        return v === 'protected_oom' || v === 'protected_policy'
            || v === 'blocked_floor' || v === 'blocked_policy';
    },

    // La percentuale nelle griglie usa PVE.widget.ProgressBar tramite
    // widgetcolumn nei file che definiscono le colonne. Non mantiene
    // renderer HTML duplicato: soglie, tema e testo vengono dal widget PVE.

    // Priorita' con colore pertinente (classi del tema): il colore affianca
    // sempre il testo, mai l'unico indicatore.
    priorityRenderer: function(v) {
        var map = {
            critical: ['critical', 'fa-exclamation-circle', gettext('Critica')],
            high: ['warning', 'fa-arrow-up', gettext('Alta')],
            normal: ['', 'fa-circle-o', gettext('Normale')],
            low: ['good', 'fa-arrow-down', gettext('Bassa')],
        };
        var e = map[v] || ['', 'fa-circle-o', v || '-'];
        return '<i class="fa fa-fw ' + e[1] + ' ' + e[0] + '"></i> ' +
            '<span class="' + e[0] + '">' + Ext.htmlEncode(e[2]) + '</span>';
    },

    actionRenderer: function(v) {
        var map = {
            increase: ['fa-arrow-up', 'warning', gettext('Aumento')],
            decrease: ['fa-arrow-down', 'good', gettext('Riduzione')],
            none: ['fa-minus', '', gettext('Nessuna')],
            blocked: ['fa-ban', 'critical', gettext('Bloccata')],
            skip: ['fa-question', '', gettext('Ignorata')],
        };
        var e = map[v] || ['fa-question', '', v || '-'];
        return '<i class="fa fa-fw ' + e[0] + ' ' + e[1] + '"></i> ' +
            Ext.htmlEncode(e[2]);
    },

    modeRenderer: function(v) {
        var map = {
            disabled: ['fa-ban', '', gettext('Disabilitato')],
            monitor: ['fa-eye', 'info-blue', gettext('Monitoraggio')],
            approval: ['fa-hand-paper-o', 'warning', gettext('Approvazione')],
            automatic: ['fa-bolt', 'good', gettext('Automatico')],
        };
        var e = map[v] || ['fa-circle-o', '', v || '-'];
        var iconCls = e[1] ? ' ' + e[1] : '';
        var textCls = e[1] ? e[1] + ' ' + e[1] + '-text' : '';
        return '<i class="fa fa-fw ' + e[0] + iconCls + '"></i> ' +
            '<span class="' + textCls + '">' + Ext.htmlEncode(e[2]) +
            '</span>';
    },
});

// ---------------------------------------------------------------------------
// Client API (stessa origine, autenticazione PVE, token CSRF)
// ---------------------------------------------------------------------------
Ext.define('PVE.rammanager.API', {
    singleton: true,

    // Endpoint nativi PVE. Si usa /api2/extjs (non /api2/json) perche'
    // Proxmox.Utils.API2Request determina l'esito da result.success, campo
    // presente solo nelle risposte extjs. Con /api2/json la richiesta
    // riuscirebbe (HTTP 200) ma verrebbe trattata come fallita.
    base: '/api2/extjs/rammanager',

    // Richiesta nativa PVE: gestisce CSRF, maschera di caricamento,
    // messaggi di errore e formato delle risposte esattamente come il resto
    // della WebGUI.
    request: function(method, path, body) {
        var me = this;
        return new Promise(function(resolve, reject) {
            Proxmox.Utils.API2Request({
                url: me.base + path,
                method: method,
                params: body === undefined ? undefined : body,
                success: function(response) {
                    resolve(response.result.data);
                },
                failure: function(response) {
                    reject(new Error(
                        response.htmlStatus || gettext('errore di rete')
                    ));
                },
            });
        });
    },

    get: function(p) { return this.request('GET', p); },
    post: function(p, b) { return this.request('POST', p, b || {}); },
    put: function(p, b) { return this.request('PUT', p, b || {}); },
    del: function(p) { return this.request('DELETE', p); },
});

// ---------------------------------------------------------------------------
// Finestra di configurazione (globale o singolo container)
// ---------------------------------------------------------------------------
var pveRamManagerConfigWindow = function(title, values, onSave) {
    // Item del form: vengono inseriti dentro proxmoxWindowEdit, che fornisce
    // nativamente validazione, pulsanti Reset/OK, maschera di caricamento e
    // gestione degli errori (stesso dialog usato da tutta la WebGUI PVE).
    var formItems = [
            {
                xtype: 'fieldset',
                title: gettext('Regolazione'),
                defaults: { anchor: '100%', labelWidth: 150 },
                items: [
                    {
                        xtype: 'numberfield', name: 'target_pct',
                        fieldLabel: gettext('Target RAM (%)'),
                        minValue: 5, maxValue: 99, decimalPrecision: 2,
                        value: values.target_pct,
                        allowBlank: false,
                    },
                    {
                        xtype: 'numberfield', name: 'tolerance_pct',
                        fieldLabel: gettext('Tolleranza (\u00B1 punti %)'),
                        minValue: 0, maxValue: 20, decimalPrecision: 2,
                        value: values.tolerance_pct,
                        allowBlank: false,
                    },
                    {
                        xtype: 'proxmoxintegerfield', name: 'poll_interval',
                        fieldLabel: gettext('Intervallo monitoraggio (s)'),
                        minValue: 1, maxValue: 60, decimalPrecision: 0,
                        value: values.poll_interval,
                    },
                    {
                        xtype: 'proxmoxintegerfield', name: 'stability_samples',
                        fieldLabel: gettext('Campioni stabili richiesti'),
                        minValue: 3, maxValue: 600, decimalPrecision: 0,
                        value: values.stability_samples,
                    },
                    {
                        xtype: 'proxmoxintegerfield', name: 'min_interval',
                        fieldLabel: gettext('Intervallo minimo (s)'),
                        minValue: 0, decimalPrecision: 0,
                        value: values.min_interval,
                    },
                ],
            },
            {
                xtype: 'fieldset',
                title: gettext('Limiti di sicurezza'),
                defaults: { anchor: '100%', labelWidth: 150 },
                items: [
                    {
                        xtype: 'numberfield', name: 'max_increase_pct',
                        fieldLabel: gettext('Aumento massimo per ciclo (%)'),
                        minValue: 1, maxValue: 100, decimalPrecision: 2,
                        value: values.max_increase_pct,
                    },
                    {
                        xtype: 'numberfield', name: 'max_decrease_pct',
                        fieldLabel: gettext('Riduzione massima per ciclo (%)'),
                        minValue: 1, maxValue: 100, decimalPrecision: 2,
                        value: values.max_decrease_pct,
                    },
                    {
                        xtype: 'proxmoxintegerfield', name: 'min_memory',
                        fieldLabel: gettext('RAM minima (MiB)'),
                        minValue: 64, decimalPrecision: 0,
                        value: values.min_memory,
                    },
                    {
                        xtype: 'proxmoxintegerfield', name: 'max_memory',
                        fieldLabel: gettext('RAM massima (MiB, 0=illimitata)'),
                        minValue: 0, decimalPrecision: 0,
                        value: values.max_memory,
                    },
                    {
                        xtype: 'proxmoxintegerfield', name: 'host_reserve',
                        fieldLabel: gettext('Riserva RAM host (MiB)'),
                        minValue: 0, decimalPrecision: 0,
                        value: values.host_reserve,
                    },
                ],
            },
    ];

    // Finestra nativa PVE: fornisce Reset/OK, validazione, maschera di
    // caricamento e gestione degli errori. Il salvataggio usa la submit
    // NATIVA (submitUrl + method + apiCallDone): 'beforesubmit' NON e' un
    // evento di Proxmox.window.Edit e i 'buttons' custom verrebbero
    // scartati, quindi non vanno usati ne' l'uno ne' gli altri.
    var win = Ext.create('Proxmox.window.Edit', {
        // PVE genera il titolo da 'subject' via Proxmox.Utils.dialog_title:
        // produce "Modifica: <subject>" come tutte le finestre native.
        // Impostare 'title' direttamente verrebbe sovrascritto.
        subject: title,
        iconCls: 'fa fa-sliders',
        width: 600,
        isCreate: false,
        submitText: gettext('Salva'),
        method: 'PUT',
        url: onSave.loadUrl,
        submitUrl: onSave.submitUrl,
        items: formItems,
        autoLoad: false,
        apiCallDone: function(success) {
            // Hook nativo, invocato a richiesta conclusa: il ricalcolo
            // avviene qui, non in un listener inesistente.
            if (success && onSave.onSaved) {
                onSave.onSaved();
            }
        },
    });
    win.show();
    return win;
};

// ---------------------------------------------------------------------------
// Storico delle regolazioni
// ---------------------------------------------------------------------------

// Apre la card di dettaglio del container usando il meccanismo nativo
// activateCard del PVE.panel.Config (stesse card, stessa navigazione).
var pveRamManagerOpenDetail = function(vmid) {
    var cfg = Ext.ComponentQuery.query('pvePanelConfig')[0];
    if (!cfg || !cfg.store) {
        // fallback: finestra dedicata se il pannello nodo non e' attivo
        Ext.create('Ext.window.Window', {
            title: gettext('Container') + ' ' + vmid,
            modal: true, width: 1100, height: 720, layout: 'fit',
            items: [{ xtype: 'pveRamManagerContainerDetail', vmid: vmid }],
        }).show();
        return;
    }
    var id = 'rammanager-container-' + vmid;
    if (!cfg.savedItems[id]) {
        cfg.savedItems[id] = {
            xtype: 'pveRamManagerContainerDetail',
            vmid: vmid,
            itemId: id,
            title: gettext('Container') + ' ' + vmid,
            iconCls: 'fa fa-cube',
        };
        cfg.addToStore && cfg.addToStore(cfg.savedItems[id], ['rammanager']);
    }
    cfg.activateCard(id);
};

var pveRamManagerHistoryWindow = function(vmid) {
    // Stessa card PVE.rammanager.History della pagina "Storico": nessuna
    // duplicazione di griglia/colonne (single source of truth).
    var win = Ext.create('Ext.window.Window', {
        title: gettext('Storico regolazioni') +
            (vmid ? ' (CT ' + vmid + ')' : ''),
        modal: true,
        width: 980,
        height: 540,
        layout: 'fit',
        items: [{
            xtype: 'pveRamManagerHistory',
            vmid: vmid,
            border: false,
        }],
    });

    win.show();
    return win;
};

// ---------------------------------------------------------------------------
// Scheda principale
// ---------------------------------------------------------------------------
Ext.define('PVE.rammanager.Panel', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveRamManagerPanel',

    // Nessun pannello laterale collassabile: la configurazione si apre in
    // finestra modale, la griglia occupa tutta l'area disponibile.
    layout: 'fit',
    border: false,

    initComponent: function() {
        var me = this;
        var U = PVE.rammanager.Utils;

        me.rows = [];
        me.cfg = null;

        me.banner = Ext.create('Ext.Component', {
            dock: 'top',
            padding: '4 8',
            style: 'font-size: 12px;',
            html: gettext('Caricamento...'),
        });

        me.store = Ext.create('Ext.data.Store', {
            fields: [
                'vmid', 'name', 'node', 'status', 'assigned', 'used',
                'used_pct', 'target_pct', 'tolerance_pct', 'target_mib',
                'mode', 'enabled', 'state', 'state_reason',
                'last_change_iso',
            ],
        });

        me.grid = Ext.create('Ext.grid.Panel', {
            border: false,
            // Regole di contrasto per il testo colorato (solo tema chiaro),
            // definite in PVE.rammanager.
            componentCls: 'prm-readable',
            store: me.store,
            selModel: { mode: 'MULTI' },
            dockedItems: [me.banner],
            columns: [
                { text: gettext('VMID'), dataIndex: 'vmid', width: 70 },
                { text: gettext('Nome'), dataIndex: 'name', width: 150,
                  renderer: function(v) {
                      return Ext.String.htmlEncode(v || '-');
                  } },
                { text: gettext('Stato'), dataIndex: 'status', width: 75,
                  renderer: function(v) {
                      return v === 'running'
                          ? '<span class="good">' + gettext('Attivo') +
                            '</span>'
                          : '<span >' + gettext('Fermo') +
                            '</span>';
                  } },
                { text: gettext('RAM assegnata'), dataIndex: 'assigned',
                  width: 115,
                  renderer: function(v) { return U.fmtMib(v); } },
                { text: gettext('RAM utilizzata'), dataIndex: 'used',
                  width: 135,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.assigned) { return '-'; }
                      return U.fmtBytes(v) + ' <span >(' +
                          (rec.data.used_pct || 0) + '%)</span>';
                  } },
                { text: gettext('Utilizzo'), dataIndex: 'used_pct', width: 85,
                  renderer: function(v, meta, rec) {
                      if (v === null || v === undefined) { return '-'; }
                      var t = Number(rec.data.target_pct);
                      var tol = Number(rec.data.tolerance_pct);
                      // Classi native PVE: 'good'/'warning'/'critical'.
                      // Prima era 'pmx-ok', che non esiste nel tema: il
                      // valore nella banda restava senza colore.
                      var cls = 'good';
                      if (v > t + tol) { cls = 'critical'; }
                      else if (v < t - tol) { cls = 'warning'; }
                      return U.text(cls, String(v) + ' %');
                  } },
                { text: gettext('Target'), dataIndex: 'target_pct', width: 75,
                  renderer: function(v) { return v + ' %'; } },
                { text: gettext('Tolleranza'), dataIndex: 'tolerance_pct',
                  width: 105,
                  renderer: function(v, meta, rec) {
                      return U.fmtTolerance(v, rec.data.target_pct);
                  } },
                { text: gettext('RAM obiettivo'), dataIndex: 'target_mib',
                  width: 115,
                  renderer: function(v) { return U.fmtMib(v); } },
                { text: gettext('Modalita'), dataIndex: 'mode', width: 110,
                  renderer: U.modeRenderer },
                { text: gettext('Monitoraggio'), dataIndex: 'state',
                  width: 155,
                  renderer: function(v, meta, rec) {
                      if (!rec.data.enabled) {
                          return gettext('non gestito');
                      }
                      var m = U.stateMeta(v);
                      var out = '<span class="' + m.c + '">' + m.t +
                          '</span>';
                      if (rec.data.state_reason) {
                          out += '<br/><span ' +
                              'style="font-size:11px">' +
                              Ext.String.htmlEncode(rec.data.state_reason) +
                              '</span>';
                      }
                      return out;
                  } },
                { text: gettext('Ultima modifica'), dataIndex: 'last_change_iso',
                  width: 140,
                  renderer: function(v) {
                      return v ? Ext.String.htmlEncode(v) : '-';
                  } },
            ],
            tbar: [
                { text: gettext('Configura selezionati'),
                  iconCls: 'fa fa-cogs',
                  handler: function() { me.bulkConfig(); } },
                { text: gettext('Abilita'),
                  iconCls: 'fa fa-toggle-on',
                  handler: function() { me.bulkEnable(true); } },
                { text: gettext('Disabilita'),
                  iconCls: 'fa fa-toggle-off',
                  handler: function() { me.bulkEnable(false); } },
                { text: gettext('Ripristina globali'),
                  iconCls: 'fa fa-undo',
                  // Rimuove gli override individuali: azione non banale,
                  // stessa marcatura dei pulsanti distruttivi PVE.
                  dangerous: true,
                  handler: function() { me.bulkReset(); } },
                '-',
                { text: gettext('Seleziona tutti'),
                  iconCls: 'fa fa-check-square-o',
                  handler: function() {
                      me.grid.getSelectionModel().selectAll();
                  } },
                '-',
                { text: gettext('Configurazione globale'),
                  iconCls: 'fa fa-sliders',
                  handler: function() { me.showGlobalConfig(); } },
                { text: gettext('Storico'),
                  iconCls: 'fa fa-history',
                  handler: function() { pveRamManagerHistoryWindow(); } },
                '->',
                { text: gettext('Aggiorna'),
                  iconCls: 'fa fa-refresh',
                  handler: function() { me.reload(); } },
            ],
        });

        // Doppio clic su una riga: configurazione individuale.
        // 'rowdblclick' e' un evento della View, non della GridPanel: si
        // ascolta su itemdblclick, che la GridPanel inoltra correttamente
        // (stesso pattern usato dalle grid PVE).
        me.grid.on('itemdblclick', function(grid, rec) {
            pveRamManagerOpenDetail(rec.get('vmid'));
        });

        // Menu contestuale su riga: convenzione nativa PVE per le azioni
        // contestuali (itemcontextmenu + Ext.menu.Menu).
        me.grid.on('itemcontextmenu', function(view, rec, item, index, e) {
            e.stopEvent();
            var vmid = rec.get('vmid');
            Ext.create('Ext.menu.Menu', {
                items: [
                    {
                        text: gettext('Apri dettaglio'),
                        iconCls: 'fa fa-fw fa-cube',
                        handler: function() { pveRamManagerOpenDetail(vmid); },
                    },
                    {
                        text: gettext('Configura'),
                        iconCls: 'fa fa-fw fa-pencil',
                        handler: function() { me.editContainer(vmid); },
                    },
                    {
                        text: gettext('Storico container'),
                        iconCls: 'fa fa-fw fa-history',
                        handler: function() { pveRamManagerHistoryWindow(vmid); },
                    },
                    '-',
                    {
                        text: gettext('Ripristina valori globali'),
                        iconCls: 'fa fa-fw fa-undo',
                        handler: function() { me.resetContainer(vmid); },
                    },
                ],
            }).showAt(e.getXY());
            return false;
        });

        me.items = [me.grid];

        me.callParent();

        // Aggiornamento periodico con il polling nativo PVE
        // (Proxmox.data.UpdateStore): interval, start/stop e distruzione
        // sono gestiti dal componente, senza task globali residui.
        me._upd = Ext.create('Proxmox.data.UpdateStore', {
            interval: 5000,
            autoStart: false,
        });
        me.mon(me._upd, 'load', function() {
            if (!me.destroyed) { me.reload(true); }
        });
        me._upd.startUpdate();

        me.on('destroy', function() {
            if (me._upd) {
                me._upd.stopUpdate();
                me._upd.destroy();
                me._upd = null;
            }
        });

        me.reload();
    },

    reload: function(quiet) {
        var me = this;
        me.seq = (me.seq || 0) + 1;
        var seq = me.seq;

        return Promise.all([
            PVE.rammanager.API.get('/containers'),
            PVE.rammanager.API.get('/config'),
        ]).then(function(res) {
            if (seq !== me.seq || me.destroyed) { return; }
            me.applyData(res[0], res[1]);
        }).catch(function(err) {
            if (seq !== me.seq || me.destroyed) { return; }
            if (!quiet && me.banner && !me.banner.destroyed) {
                me.banner.update('<span class="critical">' +
                    Ext.String.htmlEncode(err.message) + '</span>');
            }
        });
    },

    applyData: function(containers, config) {
        var me = this;
        me.rows = containers || [];
        me.cfg = config || {};

        var store = me.store;
        var data = me.rows.map(function(r) {
            var ctl = r.controller || {};
            return {
                vmid: r.vmid,
                name: r.name,
                node: r.node,
                status: r.status,
                assigned: r.max_mib || 0,
                used: r.used || 0,
                used_pct: r.used_pct,
                target_pct: r.target_pct,
                tolerance_pct: r.tolerance_pct,
                target_mib: r.target_mib,
                mode: r.mode,
                enabled: r.enabled,
                state: ctl.state,
                state_reason: ctl.reason,
                last_change_iso: ctl.last_change_iso,
            };
        });

        // Pattern PVE ResourceGrid: aggiornamento incrementale del store,
        // non loadData. VMID è l'identificatore stabile: record esistenti
        // vengono modificati, nuovi aggiunti, scomparsi rimossi. In questo
        // modo selezione e scroll non vengono resettati dal refresh.
        var seen = {};
        data.forEach(function(d) { seen[d.vmid] = d; });
        var toRemove = [];
        store.each(function(rec) {
            if (!seen[rec.get('vmid')]) { toRemove.push(rec); }
        });
        if (toRemove.length) { store.remove(toRemove); }

        store.suspendEvents();
        data.forEach(function(d) {
            var rec = store.findRecord('vmid', d.vmid, 0, false, false, true);
            if (!rec) {
                store.add(Ext.create('Ext.data.Model', d));
                return;
            }
            rec.beginEdit();
            rec.set(d);
            rec.endEdit(true);
            rec.commit(true);
        });
        store.resumeEvents(true);
        store.fireEvent('refresh', store);
        // refresh esplicito della view: resumeEvents(true) rilancia gli
        // eventi accumulati, ma se lo store era gia' popolato e i record
        // sono stati aggiornati in place ExtJS puo' non ridisegnare da solo.
        if (me.grid && me.grid.getView()) {
            me.grid.getView().refresh();
        }

        var managed = me.rows.filter(function(r) { return r.enabled; }).length;
        var monitor = me.rows.filter(function(r) {
            return r.enabled && r.mode === 'monitor';
        }).length;
        var auto = me.rows.filter(function(r) {
            return r.enabled && r.mode === 'automatic';
        }).length;
        var issues = me.rows.filter(function(r) {
            var s = (r.controller || {}).state;
            // D07: anche protezioni e blocchi sono problemi da segnalare.
            return PVE.rammanager.Utils.isProblem(s);
        }).length;

        var g = me.cfg.global || {};
        var host = me.cfg.host || {};
        var hostTxt = host.total
            ? (host.available / 1073741824).toFixed(1) + ' GiB ' +
              gettext('liberi su') + ' ' +
              (host.total / 1073741824).toFixed(1) + ' GiB'
            : '-';

        me.banner.update(
            '<b>' + gettext('RAM Manager') + '</b> \u2014 ' +
            gettext('gestiti') + ': <b>' + managed + '</b> (' +
            gettext('monitoraggio') + ': ' + monitor + ', ' +
            gettext('automatico') + ': ' + auto + ') \u2014 ' +
            gettext('problemi') + ': <span class="' +
            (issues ? 'critical' : '') + '">' + issues + '</span>' +
            ' \u2014 ' + gettext('host') + ': ' + hostTxt +
            ' \u2014 ' + gettext('globale') + ': ' + g.target_pct +
            ' % \u00B1 ' + g.tolerance_pct + ' %'
        );
    },

    // ---------------------------------------------------------------
    // Configurazione individuale (doppio clic)
    // ---------------------------------------------------------------
    // Ripristina l'ereditarieta' dei valori (rimuove l'override individuale).
    // Usa DELETE /rammanager/containers/{vmid}, con conferma come le finestre
    // native PVE (Ext.Msg.confirm).
    resetContainer: function(vmid) {
        var me = this;
        PVE.rammanager.Utils.confirm(
            gettext('Conferma'),
Ext.String.format(
                gettext('Ripristinare i valori globali per il container {0}?'),
                vmid),
 function(btn) {
                if (btn !== 'yes') {
                    return;
                }
                PVE.rammanager.API.del('/containers/' + vmid).then(
                    function() {
                        me.reload();
                    },
                    function(err) {
                        Ext.Msg.alert(gettext('Errore'), err.message);
                    });
            });
    },

    editContainer: function(vmid) {
        var me = this;
        var row = null;
        me.rows.forEach(function(r) {
            if (String(r.vmid) === String(vmid)) { row = r; }
        });
        if (!row) { return; }

        var title = gettext('Container') + ' ' + vmid +
            (row.name ? ' (' + row.name + ')' : '');

        // I campi mostrano il valore EFFETTIVO; quelli non sovrascritti
        // (override assente) sono indicati come ereditati dal globale.
        var ov = row.override || {};
        var eff = row.params || {};

        pveRamManagerConfigWindow(
            title,
            {
                target_pct: eff.target_pct,
                tolerance_pct: eff.tolerance_pct,
                poll_interval: eff.poll_interval,
                stability_samples: eff.stability_samples,
                min_interval: eff.min_interval,
                max_increase_pct: eff.max_increase_pct,
                max_decrease_pct: eff.max_decrease_pct,
                min_memory: eff.min_memory,
                max_memory: eff.max_memory,
                host_reserve: eff.host_reserve,
            },
            {
                loadUrl: '/api2/extjs/rammanager/containers/' + vmid,
                submitUrl: '/api2/extjs/rammanager/containers/' + vmid,
                onSaved: function() { me.reload(); },
            },
        );
    },

    // ---------------------------------------------------------------
    // Configurazione globale
    // ---------------------------------------------------------------
    showGlobalConfig: function() {
        var me = this;
        var g = (me.cfg && me.cfg.global) || {};

        pveRamManagerConfigWindow(
            gettext('Configurazione globale'),
            g,
            {
                loadUrl: '/api2/extjs/rammanager/config',
                submitUrl: '/api2/extjs/rammanager/config',
                onSaved: function() { me.reload(); },
            },
        );
    },

    // ---------------------------------------------------------------
    // Configurazione multipla
    // ---------------------------------------------------------------
    bulkConfig: function() {
        var me = this;
        var sel = me.grid.getSelection();
        if (!sel.length) {
            Ext.Msg.alert(gettext('Attenzione'),
                gettext('Selezionare almeno un container.'));
            return;
        }
        var vmids = sel.map(function(r) { return r.get('vmid'); });

        // Item del form per proxmoxWindowEdit: dialog nativo PVE con
        // validazione, pulsanti e gestione errori standard.
        var bulkItems = [
                {
                    xtype: 'numberfield', name: 'target_pct',
                    fieldLabel: gettext('Target RAM (%)'),
                    minValue: 5, maxValue: 99, decimalPrecision: 2,
                    emptyText: gettext('invariato'),
                },
                {
                    xtype: 'numberfield', name: 'tolerance_pct',
                    fieldLabel: gettext('Tolleranza (\u00B1 punti %)'),
                    minValue: 0, maxValue: 20, decimalPrecision: 2,
                    emptyText: gettext('invariata'),
                },
                {
                    xtype: 'combo', name: 'mode',
                    fieldLabel: gettext('Modalita'),
                    editable: false,
                    queryMode: 'local',
                    triggerAction: 'all',
                    valueField: 'value',
                    displayField: 'text',
                    store: {
                        fields: ['value', 'text'],
                        data: [
                            { value: 'disabled', text: gettext('Disabilitato') },
                            { value: 'monitor', text: gettext('Monitoraggio') },
                            { value: 'approval', text: gettext('Approvazione') },
                            { value: 'automatic', text: gettext('Automatico') },
                        ],
                    },
                    emptyText: gettext('invariata'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'host_reserve',
                    fieldLabel: gettext('Riserva RAM host (MiB)'),
                    minValue: 0, decimalPrecision: 0,
                    emptyText: gettext('invariata'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'stability_samples',
                    fieldLabel: gettext('Campioni stabili'),
                    minValue: 3, maxValue: 600, decimalPrecision: 0,
                    emptyText: gettext('invariato'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'max_increase_pct',
                    fieldLabel: gettext('Incremento massimo (%)'),
                    minValue: 1, maxValue: 100, decimalPrecision: 0,
                    emptyText: gettext('invariato'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'max_decrease_pct',
                    fieldLabel: gettext('Riduzione massima (%)'),
                    minValue: 1, maxValue: 100, decimalPrecision: 0,
                    emptyText: gettext('invariata'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'min_memory',
                    fieldLabel: gettext('RAM minima (MiB)'),
                    minValue: 64, decimalPrecision: 0,
                    emptyText: gettext('invariata'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'max_memory',
                    fieldLabel: gettext('RAM massima (MiB, 0=illimitata)'),
                    minValue: 0, decimalPrecision: 0,
                    emptyText: gettext('invariata'),
                },
                {
                    xtype: 'proxmoxintegerfield', name: 'min_interval',
                    fieldLabel: gettext('Intervallo minimo (s)'),
                    minValue: 0, decimalPrecision: 0,
                    emptyText: gettext('invariato'),
                },
        ];

        // Finestra propria con form esplicito: Proxmox.window.Edit
        // sovrascrive i `buttons` custom con il suo bottone di submit e
        // non espone getForm(). Qui servono pulsanti dedicati (Annulla /
        // Applica) e un salvataggio che NON deve andare sull'url del
        // form (andrebbe a scrivere la configurazione globale!).
        var form = Ext.create('Ext.form.Panel', {
            layout: 'anchor',
            bodyPadding: 10,
            defaults: { anchor: '100%', labelWidth: 200 },
            items: bulkItems,
        });

        var win = Ext.create('Ext.window.Window', {
            title: gettext('Configura') + ' ' + vmids.length + ' ' +
                gettext('container'),
            iconCls: 'fa fa-sliders',
            modal: true,
            width: 560,
            layout: 'fit',
            items: [form],
            buttons: [
                {
                    xtype: 'button',
                    text: gettext('Annulla'),
                    handler: function() { win.close(); },
                },
                {
                    xtype: 'button',
                    itemId: 'bulkSubmit',
                    text: gettext('Applica'),
                    iconCls: 'fa fa-check',
                    handler: function() {
                        var f = form.getForm();
                        if (!f.isValid()) {
                            Ext.Msg.alert(
                                gettext('Configurazione non valida'),
                                gettext('Controllare i valori evidenziati.'));
                            return;
                        }
                        var patch = {};
                        Ext.Object.each(f.getValues(), function(k, v) {
                            if (v !== '' && v !== null && v !== undefined) {
                                patch[k] = (k === 'mode') ? v : Number(v);
                            }
                        });
                        if (!Object.keys(patch).length) {
                            Ext.Msg.alert(gettext('Attenzione'),
                                gettext('Nessun valore da applicare.'));
                            return;
                        }
                        me.confirmBulk(vmids, patch, win);
                    },
                },
            ],
        });
        win.show();
    },

    confirmBulk: function(vmids, patch, win) {
        var me = this;

        // Riepilogo esplicito: nessuna modifica a container non elencati.
        var lines = [];
        Ext.Object.each(patch, function(k, v) {
            lines.push('<li>' + Ext.String.htmlEncode(k) + ' = ' +
                Ext.String.htmlEncode(String(v)) + '</li>');
        });
        var summary = gettext('Container interessati') + ': <b>' +
            vmids.join(', ') + '</b><ul>' + lines.join('') + '</ul>';

        if (patch.mode === 'automatic') {
            PVE.rammanager.Utils.confirm(
                gettext('Conferma modalita AUTOMATICO'),
                '<b class="critical">' +
                gettext('La modalita AUTOMATICO modifica realmente la RAM.') +
                '</b><br/><br/>' + summary,
                function(answer) {
                    if (me.destroyed || (win && win.destroyed)) { return; }
                    if (answer === 'yes') { me.doBulk(vmids, patch, win); }
                },
            );
            return;
        }

        PVE.rammanager.Utils.confirm(
            gettext('Conferma applicazione'),
            summary,
            function(answer) {
                if (me.destroyed || (win && win.destroyed)) { return; }
                if (answer === 'yes') { me.doBulk(vmids, patch, win); }
            },
        );
    },

    doBulk: function(vmids, patch, win) {
        var me = this;
        if (win) {
            var submit = win.down('#bulkSubmit');
            if (submit) { submit.setDisabled(true); }
            win.setLoading(gettext('Applicazione in corso...'));
        }
        // vmids come lista separata da virgole e params come stringa JSON:
        // il protocollo API2 url-encoded non trasporta array/oggetti
        // annidati (verrebbero serializzati con chiavi a parentesi quadre
        // e rifiutati dallo schema).
        PVE.rammanager.API.post('/apply', {
            vmids: vmids.join(','),
            params: Ext.JSON.encode(patch),
        }).then(function() {
            if (me.destroyed) {
                if (win && !win.destroyed) { win.close(); }
                return;
            }
            if (win && !win.destroyed) { win.setLoading(false); win.close(); }
            me.reload();
        }).catch(function(err) {
            if (me.destroyed) { return; }
            if (win && !win.destroyed) {
                win.setLoading(false);
                var submit = win.down('#bulkSubmit');
                if (submit) { submit.setDisabled(false); }
            }
            Ext.Msg.alert(gettext('Errore'),
                Ext.String.htmlEncode(err.message));
        });
    },

    bulkEnable: function(enable) {
        var me = this;
        var sel = me.grid.getSelection();
        if (!sel.length) {
            Ext.Msg.alert(gettext('Attenzione'),
                gettext('Selezionare almeno un container.'));
            return;
        }
        var vmids = sel.map(function(r) { return r.get('vmid'); });
        var msg = enable
            ? gettext('Abilitare il monitoraggio (modalita MONITORAGGIO) per: ')
            : gettext('Disabilitare il monitoraggio per: ');

        PVE.rammanager.Utils.confirm(
            enable ? gettext('Abilita') : gettext('Disabilita'),
            msg + '<b>' + vmids.join(', ') + '</b>?',
            function(answer) {
                if (answer !== 'yes') { return; }
                PVE.rammanager.API.post('/apply', {
                    vmids: vmids.join(','),
                    params: Ext.JSON.encode(enable
                        ? { enabled: 1, mode: 'monitor' }
                        : { enabled: 0, mode: 'disabled' }),
                }).then(function() {
                    if (!me.destroyed) { me.reload(); }
                }).catch(function(err) {
                    if (me.destroyed) { return; }
                    Ext.Msg.alert(gettext('Errore'),
                            Ext.String.htmlEncode(err.message));
                    });
            },
        );
    },

    bulkReset: function() {
        var me = this;
        var sel = me.grid.getSelection();
        if (!sel.length) {
            Ext.Msg.alert(gettext('Attenzione'),
                gettext('Selezionare almeno un container.'));
            return;
        }
        var vmids = sel.map(function(r) { return r.get('vmid'); });
        PVE.rammanager.Utils.confirm(
            gettext('Ripristina singolarmente'),
gettext('Rimuovere le configurazioni individuali (tornano ai ' +
                'valori globali) per: ') + '<b>' + vmids.join(', ') + '</b>?',
 function(answer) {
                if (answer !== 'yes') { return; }
                vmids.reduce(function(chain, vmid) {
                    return chain.then(function() {
                        return PVE.rammanager.API.del('/containers/' + vmid);
                    });
                }, Promise.resolve()).then(function() {
                    if (!me.destroyed) { me.reload(); }
                }).catch(function(err) {
                    if (me.destroyed) { return; }
                    Ext.Msg.alert(gettext('Errore'),
                        Ext.String.htmlEncode(err.message));
                });
            },
        );
    },
});
