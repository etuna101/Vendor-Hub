# VendorHub — Kenya Kiosk Keeper

VendorHub is a mobile-first business management application for kiosk and market vendors in Kenya. It brings day-to-day sales, expenses, stock, customer credit, and business reporting together in one place. The interface is available in English and Swahili, and the installable Progressive Web App (PWA) is designed for use on phones as well as desktop browsers.

Vendors create an account, verify their email, and wait for an administrator to approve access. Once approved, they can manage their own business records. The application uses Supabase authentication and database security policies to keep vendor data scoped to the signed-in account; administrators have separate tools for managing vendor access and platform settings.

## Features

- Vendor registration, sign-in, email verification, approval status, and profile management
- Record cash and credit sales, including multi-product baskets, and track customer repayments
- Maintain product inventory, record restocks and stock losses, and track business expenses
- Review sales, expenses, stock, credit balances, and business performance in the dashboard and reports
- See customer credit scores, categories, limits, overdue balances, and score history; scoring guidance is described in [Customer credit scoring](docs/credit-scoring.md)
- Receive in-app due-date notifications and prepare payment reminders. Reminders are saved in history; live SMS delivery is not currently connected in the app
- Start M-Pesa STK Push payment requests when the Supabase Edge Functions and Daraja credentials are configured
- Work with cached records while offline and review queued changes for sync when connectivity returns
- Ask the business assistant questions about vendor records; responses use the server-side Groq API when configured
- Use administrator screens for vendor approvals, admin accounts, platform statistics, assistant prompts, and AI interaction logs
- Offer authorized business-summary, product and credit lookup, and sales and expense recording tools through the app's MCP integration
- Install the PWA on a supported device for an app-like experience

M-Pesa payments and the assistant require configured server-side credentials and deployed Supabase services. The repository includes Edge Functions for SMS and reminder workflows, but the current in-app reminder flow records reminders without live SMS delivery. See [Supabase setup](supabase/OWN_SUPABASE_SETUP.md) before deploying integrations.

## Tech stack

- React 19, TypeScript, and Vite
- TanStack Start and TanStack Router
- TanStack Query
- Supabase Auth, Postgres, Row Level Security, RPCs, and Edge Functions
- Tailwind CSS and Radix UI
- Dexie / IndexedDB for offline records and sync queue
- Vite PWA plugin and Workbox
- MCP server integration

## Requirements

- Node.js and npm (or Bun)
- A configured Supabase project; see [the setup guide](supabase/OWN_SUPABASE_SETUP.md)

## Local development

Run commands from this directory (`kenya-kiosk-keeper`).

1. Install dependencies:

   ```sh
   npm install
   ```

   Or use `bun install`.

2. Create a `.env` file in the project root:

   ```dotenv
   VITE_SUPABASE_URL=https://<project-ref>.supabase.co
   VITE_SUPABASE_PUBLISHABLE_KEY=<publishable-or-anon-key>
   VITE_SUPABASE_PROJECT_ID=<project-ref>
   SUPABASE_URL=https://<project-ref>.supabase.co
   SUPABASE_PUBLISHABLE_KEY=<publishable-or-anon-key>
   GROQ_API_KEY=<server-side-groq-key>
   ```

   The Vite variables are public client configuration. `GROQ_API_KEY` is a server secret: do not prefix it with `VITE_` or expose it in browser code. The app uses only the Supabase publishable/anon key; never put a service-role key or database password in client configuration. Provider secrets for M-Pesa and SMS belong in Supabase Edge Function secrets.

3. Configure the Supabase schema, authentication, and any integrations you need by following [Supabase setup](supabase/OWN_SUPABASE_SETUP.md). The app relies on the project's tables, row-level security policies, and database RPCs. For credit score rules and limits, see [Customer credit scoring](docs/credit-scoring.md).

4. Start the development server:

   ```sh
   npm run dev
   ```

## Commands

| Command | Description |
| --- | --- |
| `npm run dev` | Start the development server |
| `npm run build` | Create a production build |
| `npm run build:dev` | Build using development mode |
| `npm run preview` | Serve the production build locally |
| `npm run lint` | Run ESLint |
| `npm run format` | Format files with Prettier |

## Project layout

```text
src/
  components/       Shared UI, navigation, and dialogs
  hooks/            Shared React hooks
  integrations/     Supabase clients and authentication middleware
  lib/              Auth, localization, reporting, assistant, MCP, and offline logic
  routes/           File-based TanStack routes for vendor, admin, and auth screens
  assets/           App images and branding
  server.ts         Server entry and error handling
supabase/
  functions/        M-Pesa, SMS, password-reset, and debt-reminder Edge Functions
  migrations/       Database migrations
  scripts/          Schema and SQL update scripts
  OWN_SUPABASE_SETUP.md
public/             PWA icons, favicon, and service worker
```

Routes are defined by files in `src/routes/`; see [route conventions](src/routes/README.md). `src/routeTree.gen.ts` is generated and should not be edited by hand.

## Deployment

Build with `npm run build` and configure the Supabase URL and publishable key for the client, plus `GROQ_API_KEY` as a server-side secret. The generated production target uses Cloudflare Workers. Deploy Supabase Edge Functions and configure their provider secrets separately if you enable M-Pesa or SMS. Follow [Supabase setup](supabase/OWN_SUPABASE_SETUP.md) for schema, auth, deployment, and secret details.

Keep database migrations and RPC definitions in sync with client changes: transactional operations such as sales, restocking, stock loss, and M-Pesa payment processing depend on them.
