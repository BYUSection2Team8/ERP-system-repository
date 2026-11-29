import { Link, NavLink, Outlet } from 'react-router-dom';
import { routes, type AppRoute } from './routes';
import { Logo } from './Logo';
import { useAuth } from '../features/auth/AuthProvider';
import { LiveIndicator } from './LiveIndicator';
import { DatabaseSwitch } from './DatabaseSwitch';
import { ReorderBell } from './ReorderBell';

const sectionOrder: AppRoute['section'][] = [
  'Overview',
  'Sales',
  'Operations',
  'Purchasing',
  'Finance',
  'System',
];

export function Layout() {
  const { session, fullName, role, signOut } = useAuth();

  return (
    <div className="shell">
      <aside className="sidebar no-print">
        <Link to="/" className="sidebar-brand" title="Dashboard">
          <Logo size={32} />
          <span>Poulson Prints</span>
        </Link>
        <nav>
          {sectionOrder.map((section) => {
            const items = routes.filter((r) => r.section === section && !r.hidden);
            if (items.length === 0) return null;
            return (
              <div key={section} className="nav-section">
                <div className="nav-heading">{section}</div>
                {items.map((r) => (
                  <NavLink key={r.path} to={r.path} end className="nav-link">
                    {r.label}
                  </NavLink>
                ))}
              </div>
            );
          })}
        </nav>
      </aside>
      <div className="main">
        <header className="topbar no-print">
          {role === 'unknown' && (
            <span className="badge warn">No profile found: apply the database migrations</span>
          )}
          <DatabaseSwitch compact />
          <LiveIndicator />
          {role === 'staff' && <ReorderBell />}
          <span className="muted">{fullName ?? session?.user.email}</span>
          <button className="btn" onClick={signOut}>
            Sign out
          </button>
        </header>
        <main className="content">
          <Outlet />
        </main>
      </div>
    </div>
  );
}
