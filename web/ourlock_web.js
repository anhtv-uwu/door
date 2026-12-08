// OurLock web helpers: Web Bluetooth (Chrome / Bluefy), localStorage
// and passkey-PRF access for the Dart web build. Async BLE/passkey
// calls never reject across the interop boundary; they resolve to
// {ok:true, ...} or {ok:false, code, message} so Dart can map codes
// to its own exception types.
(function () {
  'use strict';

  const devices = new Map();
  let notifyHandler = null;
  let disconnectHandler = null;
  let availabilityHandler = null;

  function errorCode(e) {
    const name = e && e.name ? String(e.name) : '';
    switch (name) {
      case 'NotFoundError': return 'not_found';
      case 'SecurityError':
      case 'NotAllowedError': return 'unauthorized';
      case 'NetworkError':
      case 'InvalidStateError': return 'disconnected';
      case 'NotSupportedError': return 'no_service';
      case 'AbortError': return 'timeout';
      default: return 'gatt_error';
    }
  }

  function failure(e) {
    return {
      ok: false,
      code: errorCode(e),
      message: String((e && e.message) || e || 'unknown error'),
    };
  }

  function entry(id) {
    return devices.get(id) || null;
  }

  function attachDisconnect(device) {
    if (device.__ourlockDisconnectAttached) return;
    device.__ourlockDisconnectAttached = true;
    device.addEventListener('gattserverdisconnected', function () {
      const en = entry(device.id);
      if (en) {
        en.server = null;
        en.service = null;
        en.chars.clear();
        en.handlers.clear();
      }
      if (disconnectHandler) {
        try { disconnectHandler(device.id, 'disconnected'); } catch (_) {}
      }
    });
  }

  // Embedded Web Bluetooth hosts do not all expose notification
  // values in exactly the same shape, and some reuse the backing
  // buffer between events. Always hand Dart an owned copy.
  function notificationBytes(value) {
    try {
      if (!value) return new Uint8Array(0);
      if (value instanceof Uint8Array) return value.slice();
      if (value instanceof DataView) {
        return new Uint8Array(
          value.buffer.slice(
            value.byteOffset,
            value.byteOffset + value.byteLength,
          ),
        );
      }
      if (value instanceof ArrayBuffer) return new Uint8Array(value.slice(0));
      if (ArrayBuffer.isView(value)) {
        return new Uint8Array(
          value.buffer.slice(
            value.byteOffset,
            value.byteOffset + value.byteLength,
          ),
        );
      }
      if (Array.isArray(value)) return Uint8Array.from(value);
    } catch (_) {}
    return new Uint8Array(0);
  }

  async function getCharacteristic(en, serviceUuid, charUuid) {
    if (!en.service) en.service = await en.server.getPrimaryService(serviceUuid);
    let ch = en.chars.get(charUuid);
    if (!ch) {
      ch = await en.service.getCharacteristic(charUuid);
      en.chars.set(charUuid, ch);
    }
    return ch;
  }

  window.ourlockBleIsSupported = function () {
    return !!navigator.bluetooth;
  };

  window.ourlockBleGetAvailability = async function () {
    try {
      if (!navigator.bluetooth) return false;
      return !!(await navigator.bluetooth.getAvailability());
    } catch (_) {
      return false;
    }
  };

  window.ourlockBleSetAvailabilityHandler = function (fn) {
    availabilityHandler = fn;
    if (navigator.bluetooth && navigator.bluetooth.addEventListener) {
      navigator.bluetooth.addEventListener('availabilitychanged', function (e) {
        if (availabilityHandler) {
          try { availabilityHandler(!!e.value); } catch (_) {}
        }
      });
    }
  };

  window.ourlockBleSetNotifyHandler = function (fn) { notifyHandler = fn; };
  window.ourlockBleSetDisconnectHandler = function (fn) { disconnectHandler = fn; };

  window.ourlockBleRequestDevice = async function (serviceUuid, prefixesCsv) {
    try {
      if (!navigator.bluetooth) {
        return { ok: false, code: 'unsupported', message: 'Web Bluetooth is not available in this browser' };
      }
      const filters = String(prefixesCsv || '')
        .split(',')
        .map(function (p) { return p.trim(); })
        .filter(Boolean)
        .map(function (p) { return { namePrefix: p }; });
      filters.push({ services: [serviceUuid] });
      let device;
      try {
        device = await navigator.bluetooth.requestDevice({
          filters: filters,
          optionalServices: [serviceUuid],
        });
      } catch (e) {
        if (e && e.name === 'NotFoundError') return { ok: true, cancelled: true };
        // Some Web Bluetooth hosts (incl. embedded browsers) are picky
        // about compound filters; fall back to the full picker.
        if (e && (e.name === 'TypeError' || e.name === 'SyntaxError')) {
          device = await navigator.bluetooth.requestDevice({
            acceptAllDevices: true,
            optionalServices: [serviceUuid],
          });
        } else {
          throw e;
        }
      }
      if (!device) return { ok: true, cancelled: true };
      devices.set(device.id, {
        device: device,
        server: null,
        service: null,
        chars: new Map(),
        handlers: new Map(),
      });
      attachDisconnect(device);
      return { ok: true, id: device.id, name: device.name || 'Smart lock' };
    } catch (e) {
      if (e && e.name === 'NotFoundError') return { ok: true, cancelled: true };
      return failure(e);
    }
  };

  window.ourlockBleKnownName = function (id) {
    const en = entry(id);
    return en && en.device.name ? en.device.name : null;
  };

  window.ourlockBleConnect = async function (id, serviceUuid) {
    try {
      const en = entry(id);
      if (!en) {
        return { ok: false, code: 'not_found', message: 'device not selected in this web session; scan and choose it again' };
      }
      if (!en.device.gatt) {
        return { ok: false, code: 'unsupported', message: 'GATT is not available for this device' };
      }
      en.server = en.device.gatt.connected
        ? en.device.gatt
        : await en.device.gatt.connect();
      en.service = await en.server.getPrimaryService(serviceUuid);
      // Web Bluetooth does not expose the negotiated MTU; 23 makes the
      // Dart side use conservative 20-byte writes that work everywhere.
      return { ok: true, mtu: 23 };
    } catch (e) {
      return failure(e);
    }
  };

  window.ourlockBleSubscribe = async function (id, serviceUuid, charUuid) {
    try {
      const en = entry(id);
      if (!en || !en.server) {
        return { ok: false, code: 'disconnected', message: 'not connected' };
      }
      const ch = await getCharacteristic(en, serviceUuid, charUuid);
      let handler = en.handlers.get(charUuid);
      if (!handler) {
        handler = function (event) {
          const bytes = notificationBytes(event.target.value);
          if (bytes.length === 0) return;
          if (notifyHandler) {
            try { notifyHandler(id, charUuid, bytes); } catch (_) {}
          }
        };
        en.handlers.set(charUuid, handler);
        ch.addEventListener('characteristicvaluechanged', handler);
      }
      await ch.startNotifications();
      return { ok: true };
    } catch (e) {
      return failure(e);
    }
  };

  window.ourlockBleWrite = async function (id, serviceUuid, charUuid, bytes) {
    try {
      const en = entry(id);
      if (!en || !en.server) {
        return { ok: false, code: 'disconnected', message: 'not connected' };
      }
      const ch = await getCharacteristic(en, serviceUuid, charUuid);
      if (ch.writeValueWithResponse) {
        await ch.writeValueWithResponse(bytes);
      } else {
        await ch.writeValue(bytes);
      }
      return { ok: true };
    } catch (e) {
      return failure(e);
    }
  };

  window.ourlockBleDisconnect = async function (id) {
    try {
      const en = entry(id);
      if (en) {
        for (const pair of en.chars.entries()) {
          const handler = en.handlers.get(pair[0]);
          if (handler) {
            try { pair[1].removeEventListener('characteristicvaluechanged', handler); } catch (_) {}
            try { await pair[1].stopNotifications(); } catch (_) {}
          }
        }
        en.chars.clear();
        en.handlers.clear();
        if (en.device.gatt && en.device.gatt.connected) en.device.gatt.disconnect();
        en.server = null;
        en.service = null;
      }
      return { ok: true };
    } catch (e) {
      return failure(e);
    }
  };

  // ---- localStorage (values stored there are ciphertext only) ----
  window.ourlockStorageGet = function (key) {
    try { return window.localStorage.getItem(key); } catch (_) { return null; }
  };
  window.ourlockStorageSet = function (key, value) {
    try { window.localStorage.setItem(key, value); return true; } catch (_) { return false; }
  };
  window.ourlockStorageRemove = function (key) {
    try { window.localStorage.removeItem(key); } catch (_) {}
  };
  window.ourlockStorageRemoveByPrefix = function (prefix) {
    try {
      const keys = [];
      for (let i = 0; i < window.localStorage.length; i++) {
        const key = window.localStorage.key(i);
        if (key && key.startsWith(prefix)) keys.push(key);
      }
      keys.forEach(function (key) { window.localStorage.removeItem(key); });
      return keys.length;
    } catch (_) {
      return 0;
    }
  };

  // ---- Passkeys (WebAuthn PRF) ----
  function b64encode(bytes) {
    let binary = '';
    bytes.forEach(function (b) { binary += String.fromCharCode(b); });
    return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
  }

  function b64decode(text) {
    const normalized = String(text).replace(/-/g, '+').replace(/_/g, '/');
    const padded = normalized + '='.repeat((4 - (normalized.length % 4)) % 4);
    const binary = atob(padded);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
    return out;
  }

  function prfSecret(credential) {
    try {
      const ext = credential.getClientExtensionResults
        ? credential.getClientExtensionResults()
        : {};
      const first = ext && ext.prf && ext.prf.results && ext.prf.results.first;
      return first ? b64encode(new Uint8Array(first)) : null;
    } catch (_) {
      return null;
    }
  }

  window.ourlockPasskeyAvailable = async function () {
    try {
      if (!window.PublicKeyCredential || !navigator.credentials) return false;
      if (!PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable) return true;
      return !!(await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable());
    } catch (_) {
      return false;
    }
  };

  window.ourlockPasskeyGet = async function (credentialIdB64, saltB64) {
    try {
      const publicKey = {
        challenge: crypto.getRandomValues(new Uint8Array(32)),
        timeout: 60000,
        userVerification: 'required',
        extensions: { prf: { eval: { first: b64decode(saltB64) } } },
      };
      if (credentialIdB64) {
        publicKey.allowCredentials = [{ id: b64decode(credentialIdB64), type: 'public-key' }];
      }
      const credential = await navigator.credentials.get({ publicKey: publicKey });
      if (!credential) return { ok: false, code: 'failed' };
      const secret = prfSecret(credential);
      if (!secret) return { ok: false, code: 'no_prf' };
      return {
        ok: true,
        credentialId: b64encode(new Uint8Array(credential.rawId)),
        secret: secret,
      };
    } catch (e) {
      return { ok: false, code: 'failed', message: String((e && e.message) || e) };
    }
  };

  window.ourlockPasskeyCreate = async function (saltB64) {
    try {
      if (!(await window.ourlockPasskeyAvailable())) {
        return { ok: false, code: 'unsupported' };
      }
      const credential = await navigator.credentials.create({
        publicKey: {
          challenge: crypto.getRandomValues(new Uint8Array(32)),
          rp: { name: 'OurLock' },
          user: {
            id: crypto.getRandomValues(new Uint8Array(16)),
            name: 'ourlock',
            displayName: 'OurLock',
          },
          pubKeyCredParams: [
            { type: 'public-key', alg: -7 },
            { type: 'public-key', alg: -257 },
          ],
          authenticatorSelection: {
            authenticatorAttachment: 'platform',
            residentKey: 'required',
            userVerification: 'required',
          },
          timeout: 60000,
          extensions: { prf: { eval: { first: b64decode(saltB64) } } },
        },
      });
      if (!credential) return { ok: false, code: 'failed' };
      const id = b64encode(new Uint8Array(credential.rawId));
      let secret = prfSecret(credential);
      if (!secret) {
        const got = await window.ourlockPasskeyGet(id, saltB64);
        if (got.ok) secret = got.secret;
      }
      return secret
        ? { ok: true, credentialId: id, secret: secret }
        : { ok: false, code: 'no_prf', credentialId: id };
    } catch (e) {
      return { ok: false, code: 'failed', message: String((e && e.message) || e) };
    }
  };
})();
