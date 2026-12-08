import http from 'k6/http';
import { check } from 'k6';

export const options = {
  stages: [
    { duration: '2m', target: 40 },
    { duration: '5m', target: 55 },
    { duration: '9m', target: 15 },
  ],
};

const BASE = __ENV.ALB_URL.replace(/\/$/, '');

export default function () {
  const res = http.get(`${BASE}/`);
  check(res, { 'GET / is 200': (r) => r.status === 200 });

  const matches = res.body ? res.body.match(/\/items\/(\d+)\/swap-state/g) || [] : [];
  const ids = matches.map((m) => m.split('/')[2]);
  const r = Math.random();

  if (r < 0.10 && ids.length > 0) {
    const id = ids[Math.floor(Math.random() * ids.length)];
    const toggle = http.get(`${BASE}/items/${id}/swap-state`);
    check(toggle, { 'toggle is 200': (x) => x.status === 200 });
  } else if (r < 0.17 && ids.length < 40) {
    const label = `load-${__VU}-${__ITER}-${Math.floor(Math.random() * 100000)}`;
    const add = http.post(`${BASE}/items/add`, { new_item: label });
    check(add, { 'add is 200': (x) => x.status === 200 });
  } else if (r < 0.20 && ids.length > 20) {
    const id = ids[Math.floor(Math.random() * ids.length)];
    const del = http.get(`${BASE}/items/${id}/delete`);
    check(del, { 'delete is 200': (x) => x.status === 200 });
  }
}
