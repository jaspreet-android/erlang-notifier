import tailwindcss from '@tailwindcss/vite'
import react from '@vitejs/plugin-react'
import { defineConfig, loadEnv } from 'vite'

// https://vite.dev/config/
export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), '')
  const backendTarget = env.DEV_PROXY_TARGET || 'http://localhost:8081'

  return {
    plugins: [react(), tailwindcss()],
    server: {
      proxy: {
        '/v1': {
          target: backendTarget,
          changeOrigin: true,
        },
        '/v3': {
          target: backendTarget,
          changeOrigin: true,
        },
        '/health': {
          target: backendTarget,
          changeOrigin: true,
        },
        '/metrics': {
          target: backendTarget,
          changeOrigin: true,
          bypass(req) {
            if (req.method === 'GET' && req.headers.accept?.includes('text/html')) {
              return '/index.html'
            }
          },
        },
        '/api-docs': {
          target: backendTarget,
          changeOrigin: true,
        },
      },
    },
  }
})
