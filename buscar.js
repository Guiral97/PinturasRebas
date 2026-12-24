// Búsqueda común de todas las pantallas.
// Primero salen las coincidencias directas (sin importar tildes, mayúsculas,
// orden de las palabras, plurales ni abreviaturas como "gal" o "1/4"), después
// las parciales (faltan palabras) y al final las sugerencias: errores de
// escritura ("poliuretno") y ortografía parecida ("varnis").
// Los códigos y números no se "corrigen": P400 nunca sugiere P600.
(() => {
  'use strict';

  const VACIAS = new Set(['de', 'del', 'la', 'el', 'los', 'las', 'para', 'con', 'y', 'e', 'o', 'un', 'una']);
  const GRUPOS = [
    ['galon', 'gal', 'gl', 'gln'], ['litro', 'lt', 'lts'], ['cuarto', 'cto', '1/4'], ['octavo', '1/8'],
    ['poliuretano', 'pu'], ['thinner', 'tiner', 'thiner', 'disolvente'], ['gramos', 'gr', 'grs'], ['unidad', 'und', 'un']
  ];
  const SINONIMOS = new Map();
  GRUPOS.forEach((g) => g.forEach((p) => SINONIMOS.set(p, g.filter((x) => x !== p))));

  const POR_LOTE = 150;         // ids por consulta, para que la dirección no quede demasiado larga

  const normalizar = (t) => String(t ?? '').normalize('NFD').replace(/\p{Diacritic}/gu, '').toLowerCase();
  const palabrasDe = (t) => normalizar(t).replace(/(\d),(\d)/g, '$1.$2').split(/[^a-z0-9/.]+/)
    .map((p) => p.replace(/^[./]+|[./]+$/g, '')).filter(Boolean);

  // Cómo suena: b/v, s/z/c, ll/y, g/j, h muda y letras dobles
  const sonido = (p) => p.replace(/ch/g, '#').replace(/h/g, '').replace(/v/g, 'b').replace(/c(?=[ei])/g, 's')
    .replace(/qu|[cq]/g, 'k').replace(/g(?=[ei])/g, 'j').replace(/z/g, 's').replace(/ll/g, 'y').replace(/(.)\1+/g, '$1');

  // Letras cambiadas, faltantes, sobrantes o invertidas entre dos palabras (con tope)
  function distancia(a, b, max) {
    if (Math.abs(a.length - b.length) > max) return max + 1;
    let antes = [], fila = Array.from({ length: b.length + 1 }, (_, j) => j);
    for (let i = 1; i <= a.length; i++) {
      const nueva = [i];
      for (let j = 1; j <= b.length; j++) {
        nueva[j] = Math.min(fila[j] + 1, nueva[j - 1] + 1, fila[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
        if (i > 1 && j > 1 && a[i - 1] === b[j - 2] && a[i - 2] === b[j - 1]) nueva[j] = Math.min(nueva[j], antes[j - 2] + 1);
      }
      if (Math.min(...nueva) > max) return max + 1;
      antes = fila;
      fila = nueva;
    }
    return fila[b.length];
  }

  const preparados = new Map();
  function preparar(texto) {
    let p = preparados.get(texto);
    if (!p) {
      const palabras = palabrasDe(texto);
      // "p400" también se encuentra como "400"
      palabras.slice().forEach((w) => { const t = w.match(/[a-z]+|\d+(?:[./]\d+)?/g); if (t && t.length > 1) palabras.push(...t); });
      p = { palabras: [...new Set(palabras)], junto: normalizar(texto).replace(/[^a-z0-9]/g, ''), frase: palabrasDe(texto).join(' ') };
      if (preparados.size > 20000) preparados.clear();
      preparados.set(texto, p);
    }
    return p;
  }

  // Qué tanto coincide una palabra buscada con un texto: 0 = nada; 60 o más = directa
  function puntos(q, item) {
    const conNumero = /\d/.test(q);
    let mejor = 0;
    for (const w of item.palabras) {
      if (w === q) return 100;
      if (w.startsWith(q) && !(conNumero && w[q.length] === '/')) mejor = Math.max(mejor, 85);
      else if (q.length >= 3 && !q.includes('/') && w.includes(q)) mejor = Math.max(mejor, 70);
    }
    if ((SINONIMOS.get(q) || []).some((s) => item.palabras.includes(s))) return Math.max(mejor, 80);
    if (mejor) return mejor;

    const junto = q.replace(/[^a-z0-9]/g, '');
    if (junto.length >= 3 && !q.includes('/') && item.junto.includes(junto)) return 65;

    if (conNumero || q.length < 3) return 0;
    // Plural o singular
    const raiz = q.length > 4 && q.endsWith('es') ? q.slice(0, -2) : q.length > 3 && q.endsWith('s') ? q.slice(0, -1) : '';
    if (raiz && item.palabras.some((w) => w === raiz || w === `${raiz}o` || w === `${raiz}a` || w === raiz + q.slice(raiz.length))) return 75;

    if (q.length < 4) return 0;
    const sq = sonido(q);
    const max = q.length >= 8 ? 2 : 1;
    for (const w of item.palabras) {
      if (/\d/.test(w)) continue;
      const sw = sonido(w);
      if (sw.startsWith(sq)) return 55;
      const d = Math.min(
        distancia(q, w, max),
        w.length > q.length ? distancia(q, w.slice(0, q.length), max) : max + 1,   // palabra a medio escribir
        distancia(sq, sw.slice(0, Math.max(sq.length, 1)), max));
      if (d <= max) mejor = Math.max(mejor, 50 - d * 8);
    }
    return mejor;
  }

  /**
   * Filtra `lista` con lo que se escribió en `consulta`.
   * textoDe(item) devuelve el texto donde buscar.
   * relevancia: true ordena las directas de la mejor a la peor; si no, conservan el orden de la lista.
   * Devuelve { directas, sugeridas, todas } (todas = directas y luego sugeridas).
   */
  function filtrar(lista, consulta, textoDe, { relevancia = false } = {}) {
    let buscadas = palabrasDe(consulta);
    if (!buscadas.length) return { directas: lista.slice(), sugeridas: [], todas: lista.slice() };
    const utiles = buscadas.filter((w) => !VACIAS.has(w));
    if (utiles.length) buscadas = utiles;
    const frase = palabrasDe(consulta).join(' ');

    const directas = [], parciales = [], parecidas = [];
    lista.forEach((x, i) => {
      const item = preparar(String(textoDe(x) ?? ''));
      let total = 0, halladas = 0, directa = true, larga = false, numero = true, exactas = 0;
      for (const q of buscadas) {
        const p = puntos(q, item);
        if (p) { halladas++; total += p; if (q.length >= 4) larga = true; if (p >= 60) exactas++; }
        else if (/\d/.test(q)) numero = false;
        if (p < 60) directa = false;
      }
      if (!halladas) return;
      const r = { x, i, nota: total / buscadas.length + (item.frase.includes(frase) ? 30 : 0) };
      if (directa) directas.push(r);
      else if (halladas === buscadas.length) parecidas.push(r);
      // Parcial: faltan palabras, pero alguna coincide de verdad (los números tienen que estar)
      else if (larga && numero) (exactas ? parciales : parecidas).push({ ...r, nota: (halladas / buscadas.length) * 40 + r.nota / 100 });
    });

    const mejores = (a, b) => b.nota - a.nota || a.i - b.i;
    if (relevancia) directas.sort(mejores);
    // Después de las directas: primero las parciales y al final las recomendaciones
    const d = directas.map((r) => r.x);
    const s = parciales.sort(mejores).concat(parecidas.sort(mejores)).map((r) => r.x);
    return { directas: d, sugeridas: s, todas: d.concat(s) };
  }

  // ---------- Productos consultados en vivo (caja, pedidos, cotizaciones) ----------
  // Se baja un índice liviano del catálogo (2 minutos en memoria) y solo de los
  // resultados se piden el precio y el stock del momento.
  let indice = null, indiceEn = 0;
  async function cargarIndice(db) {
    const todo = [];
    for (let desde = 0; ; desde += 1000) {
      const res = await db.from('v_catalogo').select('id, etiqueta, codigo_barras, sku, madre_id, fraccion')
        .eq('activo', true).order('etiqueta').order('id').range(desde, desde + 999);
      if (res.error) return res;
      todo.push(...res.data);
      if (res.data.length < 1000) break;
    }
    indice = todo;
    indiceEn = Date.now();
    return { data: todo };
  }

  const textoProducto = (p) => `${p.etiqueta} ${p.codigo_barras ?? ''} ${p.sku ?? ''}`;

  // Cada presentación completa queda junto a sus partes, de la medida mayor a la menor
  // (alfabéticamente saldría 1/16, 1/32, 1/4… y el galón de último).
  const medida = (p) => (p.madre_id ? Number(p.fraccion) : 1);
  function porMedida(lista) {
    const grupos = new Map();
    lista.forEach((p) => {
      const clave = p.madre_id ?? p.id;
      if (!grupos.has(clave)) grupos.set(clave, []);
      grupos.get(clave).push(p);
    });
    return [...grupos.values()].flatMap((g) => g.sort((a, b) => medida(b) - medida(a)));
  }

  /** Lo que se muestra de un filtrar(): { lista, directas }, sin tope y con las medidas en orden. */
  function ordenar(r) {
    const directas = porMedida(r.directas);
    return { lista: directas.concat(porMedida(r.sugeridas)), directas: directas.length };
  }

  /** Devuelve { data, directas, error, status }: data = todas las filas de v_catalogo que coinciden. */
  async function enCatalogo(db, texto, campos) {
    const buscarEnIndice = () => filtrar(indice, texto, textoProducto, { relevancia: true });
    let nuevo = false;
    if (!indice || Date.now() - indiceEn > 120000) {
      const res = await cargarIndice(db);
      if (res.error) return res;
      nuevo = true;
    }
    let r = buscarEnIndice();
    if (!r.directas.length && !nuevo) {   // puede ser un producto recién creado
      const res = await cargarIndice(db);
      if (res.error) return res;
      r = buscarEnIndice();
    }
    const { lista: elegidos, directas } = ordenar(r);
    if (!elegidos.length) return { data: [], directas: 0 };
    const filas = [];
    for (let i = 0; i < elegidos.length; i += POR_LOTE) {
      const res = await db.from('v_catalogo').select(campos).eq('activo', true)
        .in('id', elegidos.slice(i, i + POR_LOTE).map((p) => p.id));
      if (res.error) return res;
      filas.push(...res.data);
    }
    const porId = new Map(filas.map((p) => [p.id, p]));
    const data = elegidos.map((p) => porId.get(p.id)).filter(Boolean);
    return { data, directas: elegidos.slice(0, directas).filter((p) => porId.has(p.id)).length };
  }

  // ---------- Separador "Sugerencias" ----------
  const titulo = (hayDirectas) => (hayDirectas ? 'Coincidencias parciales y sugerencias' : 'No hay coincidencias exactas. ¿Buscabas alguno de estos?');
  const separador = {
    li: (hayDirectas) => `<li class="sug-sep" role="presentation">${titulo(hayDirectas)}</li>`,
    fila: (hayDirectas, columnas) => `<tr class="sug-fila"><td class="sug-sep" colspan="${columnas}">${titulo(hayDirectas)}</td></tr>`,
    bloque: (hayDirectas) => `<p class="sug-sep">${titulo(hayDirectas)}</p>`
  };
  /** Une los HTML de las filas y pone el separador antes de la primera sugerencia. */
  function unir(filas, directas, sep) {
    const html = filas.slice();
    if (directas < html.length) html.splice(directas, 0, sep(directas > 0));
    return html.join('');
  }

  const estilo = document.createElement('style');
  estilo.textContent = `
    .sug-sep { list-style: none; grid-column: 1 / -1; margin: 0; padding: .45rem .75rem; font-size: .85rem;
      font-weight: 600; text-align: left; color: var(--suave); border-bottom: 1px solid var(--linea); }
    @media (max-width: 700px) { .sug-fila, .sug-fila > td.sug-sep { display: block; } }`;
  document.head.appendChild(estilo);


  window.Buscar = { normalizar, filtrar, enCatalogo, ordenar, separador, unir };
})();
