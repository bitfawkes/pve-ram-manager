/*
 * Registrazione della voce "RAM Manager" nel menu di navigazione datacenter.
 *
 * Requisiti:
 *  - voce di PRIMO LIVELLO (non dentro il sottomenu Redis);
 *  - subito PRIMA di "Replica";
 *  - con un proprio sottomenu (Panoramica, Container, Configurazione
 *    globale, Storico);
 *  - nessuna alterazione delle altre voci.
 *
 * COME FUNZIONA IL MENU IN PVE 9 (verificato in PVE.panel.Config,
 * pvemanagerlib.js):
 *   me.insertNodes(me.items) trasforma ogni voce in un nodo dell'albero:
 *     id       = item.itemId
 *     text     = item.title
 *     groups   = sottomenu (item.groups, consumato con shift())
 *   e registra il COMPONENTE in me.savedItems[item.itemId].
 *   Il click su un nodo chiama activateCard(node.data.id), che crea il
 *   componente da me.savedItems[cardid].
 *
 * Quindi NON basta aggiungere nodi allo store (il click non troverebbe il
 * componente): bisogna aggiungere le voci all'array passato a insertNodes,
 * prima che PVE lo converta. E' lo stesso meccanismo usato dall'estensione
 * Redis, e funziona anche in presenza del suo override perche' agisce sui
 * dati in ingresso, non sul metodo.
 */
Ext.ns('PVE.rammanager');

Ext.define('PVE.rammanager.Menu', {
    singleton: true,

    register: function() {
        var me = PVE.rammanager.Menu;
        if (me._hooked) {
            return;
        }
        me._hooked = true;

        // Chain NON distruttivo: si memorizza il metodo precedente (che puo'
        // essere quello dell'estensione Redis) e lo si richiama. L'override
        // e' limitato a PVE.node.Config (stesso target di pve-redis.js):
        // nessuna patch della classe base PVE.panel.Config, che serve tutti
        // gli altri pannelli (qemu, lxc, storage, dc).
        var previous = PVE.node.Config.prototype.insertNodes;

        Ext.override(PVE.node.Config, {
            insertNodes: function(items) {
                try {
                    me.inject(items, this);
                } catch (e) {
                    console.error('rammanager: iniezione menu fallita', e);
                }
                return previous.apply(this, arguments);
            },
        });
    },

    // Aggiunge header + sottomenu all'array delle voci, prima di "Replica".
    inject: function(items, panel) {
        var me = PVE.rammanager.Menu;
        if (!items || !items.length) {
            return;
        }
        if (items.some(function(i) {
            return i.itemId === 'rammanager';
        })) {
            return;
        }
        // Il pannello RAM Manager va solo nel menu del nodo, non in quello
        // del Datacenter, delle VM o degli storage.
        if (panel && panel.pveSelNode &&
            panel.pveSelNode.data &&
            panel.pveSelNode.data.type !== 'node') {
            return;
        }

        var header = {
            itemId: 'rammanager',
            title: gettext('RAM Manager'),
            // Voce principale = dashboard (Stato / Risorse / Container).
            xtype: 'pveRamManagerDashboard',
            iconCls: 'fa fa-microchip',
            expandedOnInit: true,
        };

        // Niente voce "Panoramica": la voce principale "RAM Manager" e' gia'
        // il riepilogo (Dashboard), come in PVE dove il Sommario del nodo e'
        // un'unica schermata. Una seconda pagina di riepilogo duplicherebbe
        // le stesse informazioni, contro la convenzione nativa.
        var children = [
            ['rammanager-orchestration', gettext('Orchestrazione'),
             'pveRamManagerOrchestration', 'fa fa-sitemap'],
            ['rammanager-containers', gettext('Container'),
             'pveRamManagerPanel', 'fa fa-cubes'],
            ['rammanager-groups', gettext('Gruppi'),
             'pveRamManagerGroups', 'fa fa-object-group'],
            ['rammanager-policies', gettext('Politiche'),
             'pveRamManagerPolicies', 'fa fa-balance-scale'],
            ['rammanager-activity', gettext('Attività'),
             'pveRamManagerActivity', 'fa fa-tasks'],
            ['rammanager-settings', gettext('Configurazione globale'),
             'pveRamManagerSettings', 'fa fa-sliders'],
            ['rammanager-history', gettext('Storico'),
             'pveRamManagerHistory', 'fa fa-history'],
        ].map(function(c) {
            return {
                itemId: c[0],
                title: c[1],
                xtype: c[2],
                iconCls: c[3],
                groups: ['rammanager'],
            };
        });

        // Posizione: subito PRIMA di "Replica".
        var pos = -1;
        items.forEach(function(i, idx) {
            if (i.itemId === 'replication') {
                pos = idx;
            }
        });

        var all = [header].concat(children);
        if (pos >= 0) {
            Array.prototype.splice.apply(items, [pos, 0].concat(all));
        } else {
            Array.prototype.push.apply(items, all);
        }
    },
});

Ext.onReady(function() {
    try {
        PVE.rammanager.Menu.register();
    } catch (e) {
        console.error('rammanager: registrazione menu fallita', e);
    }
});
