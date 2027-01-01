/*
 * SCU upload ping
 *
 * Plays a short sound when new intel, a new case or a new document appears,
 * and a different one when someone starts a chat with you or messages you.
 * Loaded by every signed-in page, after the page has created supabaseClient.
 *
 * It asks the database for new records every 20 seconds, using the signed-in
 * officer's own permissions, so nobody is alerted to a record they can't see.
 * Chat messages are also picked up straight away where live updates are on.
 */
(() => {
    'use strict';

    const POLL_MS = 20000;
    // Re-read a little before the newest known record, so a record that was
    // saved slightly out of order is not missed.
    const OVERLAP_MS = 120000;
    // Carry on from the previous page if it was open this recently.
    const RESUME_MS = 120000;
    const SOUND_KEY = 'scuPingSound';
    const PLAYED_KEY = 'scuPingPlayed';
    const FULL_INTEL_ROLES = ['master'];

    if (typeof supabaseClient === 'undefined') {
        console.error('Upload ping: supabaseClient was not found on this page.');
        return;
    }

    let sources = null;
    let stateKey = '';
    let state = {};
    let polling = false;
    let chatWaiting = false;
    let connectionLost = false;
    let audio = null;
    let button = null;

    /* ---------- storage (may be blocked by the browser) ---------- */

    function read(store, key) {
        try {
            return JSON.parse(window[store].getItem(key));
        } catch {
            return null;
        }
    }

    function write(store, key, value) {
        try {
            window[store].setItem(key, JSON.stringify(value));
        } catch (error) {
            console.warn('Upload ping: could not save state.', error);
        }
    }

    /* ---------- sound ---------- */

    let soundOn = read('localStorage', SOUND_KEY) !== false;

    function soundReady() {
        return Boolean(audio) && audio.state === 'running';
    }

    // Browsers only allow sound after a click or key press on the page.
    function unlockSound() {
        if (!soundOn) return Promise.resolve();
        if (!audio) {
            audio = new AudioContext();
            audio.onstatechange = updateButton;
        }
        return audio.state === 'running' ? Promise.resolve() : audio.resume();
    }

    const UPLOAD_NOTES = [[880, 0], [1318.5, 0.12]];
    const CHAT_NOTES = [[659.3, 0], [659.3, 0.14], [987.8, 0.28]];

    function playPing(notes) {
        notes.forEach(([frequency, delay]) => {
            const start = audio.currentTime + delay;
            const tone = audio.createOscillator();
            const volume = audio.createGain();
            tone.frequency.value = frequency;
            volume.gain.setValueAtTime(0.0001, start);
            volume.gain.exponentialRampToValueAtTime(0.2, start + 0.015);
            volume.gain.exponentialRampToValueAtTime(0.0001, start + 0.4);
            tone.connect(volume).connect(audio.destination);
            tone.start(start);
            tone.stop(start + 0.45);
        });
    }

    // With several SCU tabs open, only the first one to notice plays.
    function claim(keys) {
        const now = Date.now();
        const played = Object.fromEntries(
            Object.entries(read('localStorage', PLAYED_KEY) || {})
                .filter(([, time]) => now - time < 600000)
        );
        const fresh = keys.filter(key => !played[key]);
        fresh.forEach(key => { played[key] = now; });
        write('localStorage', PLAYED_KEY, played);
        return fresh.length > 0;
    }

    /* ---------- button ---------- */

    function addButton() {
        button = document.createElement('button');
        button.type = 'button';
        button.id = 'uploadPingButton';
        button.style.cssText =
            'position:fixed;left:14px;bottom:14px;z-index:900;width:auto;margin:0;' +
            'padding:8px 12px;border-radius:5px;background:#111821;' +
            'font:bold 11px Arial,sans-serif;letter-spacing:.5px;cursor:pointer;';
        button.addEventListener('click', async () => {
            soundOn = !(soundOn && soundReady());
            write('localStorage', SOUND_KEY, soundOn);
            updateButton();
            if (soundOn) {
                await unlockSound();
                playPing(UPLOAD_NOTES);
                updateButton();
            }
        });
        document.body.appendChild(button);
        updateButton();
    }

    function updateButton() {
        if (!button) return;
        let look = ['🔔 SOUND ON', '#86efac', 'You will hear a ping for chat messages and new intel, cases and documents. Click to turn off.'];
        if (!soundOn) {
            look = ['🔕 SOUND OFF', '#9aa7b3', 'Click to hear a ping for chat messages and new intel, cases and documents.'];
        } else if (!soundReady()) {
            look = ['🔔 CLICK TO ENABLE SOUND', '#fcd34d', 'Your browser needs one click on this page before it will play sound.'];
        } else if (connectionLost) {
            look = ['⚠ SOUND: RECONNECTING', '#fca5a5', 'Could not check for new uploads. Trying again.'];
        }
        button.textContent = look[0];
        button.style.color = look[1];
        button.style.border = '1px solid ' + look[1];
        button.title = look[2];
    }

    /* ---------- checking for new records ---------- */

    function recent(table, columns, adjust = query => query) {
        return cursor => {
            let query = adjust(supabaseClient.from(table).select(columns));
            if (cursor) {
                query = query.gte('created_at', new Date(Date.parse(cursor) - OVERLAP_MS).toISOString());
            }
            return query.order('created_at', { ascending: false }).limit(200);
        };
    }

    // Chats this officer is in, leaving out ones they can only look in on.
    async function myRoomIds(userId) {
        const { data, error } = await supabaseClient
            .from('chat_room_members')
            .select('room_id')
            .eq('user_id', userId)
            .eq('observer', false);
        if (error) throw error;
        return data.map(row => row.room_id);
    }

    function buildSources(userId, role) {
        const list = [
            { name: 'case', load: recent('cases', 'id, created_at') },
            { name: 'document', load: recent('documents', 'id, created_at') },
            // Reassigned intel keeps its original date, so an officer's own
            // intel is compared by id instead of by date.
            {
                name: 'my-intel',
                load: () => supabaseClient
                    .from('intel_submissions')
                    .select('id, created_at')
                    .eq('recipient_id', userId)
                    .order('created_at', { ascending: false })
            },
            // Being added to a chat, compared by id because the chat may be old.
            {
                name: 'chat-room',
                load: async () => supabaseClient
                    .from('chat_rooms')
                    .select('id, created_at')
                    .in('id', await myRoomIds(userId))
                    .neq('created_by', userId)
                    .order('created_at', { ascending: false })
            },
            {
                name: 'chat-message',
                load: async cursor => {
                    const roomIds = await myRoomIds(userId);
                    return recent('chat_messages', 'id, created_at',
                        query => query.in('room_id', roomIds).neq('sender_id', userId))(cursor);
                }
            }
        ];
        if (FULL_INTEL_ROLES.includes(role)) {
            list.push(
                // One submission makes a row per recipient; count it once.
                {
                    name: 'intel',
                    load: recent('intel_submissions', 'id, intel_group_id, created_at'),
                    id: row => row.intel_group_id || row.id
                },
                {
                    name: 'non-scu-intel',
                    load: recent('non_scu_intel_submissions', 'id, created_at',
                        query => query.eq('status', 'unassigned'))
                }
            );
        }
        return list;
    }

    // Returns false when this person should not get pings.
    async function start() {
        const { data: { session }, error: sessionError } = await supabaseClient.auth.getSession();
        if (sessionError) throw sessionError;
        if (!session) return false;

        const { data: officer, error } = await supabaseClient
            .from('officers')
            .select('role, active')
            .eq('id', session.user.id)
            .single();
        if (error) throw error;

        const role = String(officer.role || '').trim().toLowerCase();
        if (officer.active !== true) return false;

        stateKey = 'scuPingState:' + session.user.id;
        const saved = read('sessionStorage', stateKey);
        if (saved && Date.now() - saved.savedAt < RESUME_MS) state = saved.sources;

        // Probationary officers hear chat only.
        sources = buildSources(session.user.id, role)
            .filter(source => role !== 'probationary' || isChat(source.name));
        listenForMessages(session.user.id);
        addButton();
        unlockSound().catch(() => {});
        return true;
    }

    function listenForMessages(userId) {
        supabaseClient
            .channel('scu-ping-chat-' + userId)
            .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'chat_messages' },
                change => {
                    if (change.new.sender_id !== userId) poll(true);
                })
            .subscribe();
    }

    function isChat(name) {
        return name.startsWith('chat-');
    }

    // Returns the keys of records that were not there on the last check.
    async function check(source) {
        const before = state[source.name];
        const { data, error } = await source.load(before && before.cursor);
        if (error) throw error;

        const ids = data.map(source.id || (row => row.id)).map(String);
        const newest = data.length ? data[0].created_at : null;
        state[source.name] = {
            ids,
            cursor: before && (!newest || Date.parse(newest) < Date.parse(before.cursor))
                ? before.cursor
                : newest
        };
        if (!before) return [];
        const known = new Set(before.ids);
        return ids.filter(id => !known.has(id)).map(id => source.name + ':' + id);
    }

    async function poll(chatOnly = false) {
        if (polling) {
            if (chatOnly) chatWaiting = true;
            return;
        }
        polling = true;
        try {
            if (!sources && !(await start())) {
                stopTimer();
                return;
            }
            const due = chatOnly ? sources.filter(source => isChat(source.name)) : sources;
            const results = await Promise.allSettled(due.map(check));
            results.forEach((result, index) => {
                if (result.status === 'rejected') {
                    console.warn('Upload ping: could not check ' + due[index].name + '.', result.reason);
                }
            });
            connectionLost = results.every(result => result.status === 'rejected');
            write('sessionStorage', stateKey, { savedAt: Date.now(), sources: state });

            const added = results.flatMap(result => result.value || []);
            if (added.length && soundOn && soundReady() && claim(added)) {
                playPing(added.some(isChat) ? CHAT_NOTES : UPLOAD_NOTES);
            }
        } catch (error) {
            console.warn('Upload ping: could not start, trying again shortly.', error);
        } finally {
            polling = false;
            updateButton();
            if (chatWaiting) {
                chatWaiting = false;
                poll(true);
            }
        }
    }

    /* ---------- timer ---------- */

    // Browsers slow down normal timers in background tabs, but not ones that
    // run in a worker.
    let stopTimer = () => {};

    function startTimer() {
        try {
            const url = URL.createObjectURL(new Blob(
                ['setInterval(() => postMessage(0), ' + POLL_MS + ')'],
                { type: 'text/javascript' }
            ));
            const worker = new Worker(url);
            worker.onmessage = () => poll();
            stopTimer = () => worker.terminate();
        } catch {
            const timer = setInterval(() => poll(), POLL_MS);
            stopTimer = () => clearInterval(timer);
        }
    }

    ['click', 'keydown'].forEach(type => {
        document.addEventListener(type, event => {
            if (button && !button.contains(event.target)) unlockSound().catch(() => {});
        }, true);
    });

    // Turning sound on or off applies to every open SCU tab.
    window.addEventListener('storage', event => {
        if (event.key !== SOUND_KEY) return;
        soundOn = read('localStorage', SOUND_KEY) !== false;
        unlockSound().catch(() => {});
        updateButton();
    });

    startTimer();
    poll();
})();
