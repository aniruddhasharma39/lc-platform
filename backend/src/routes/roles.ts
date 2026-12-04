import { Router } from 'express';
import { z } from 'zod';
import { prisma } from '../lib/prisma';
import { authenticate, isDeveloperUser, requireAdmin, requireModule } from '../middleware/auth';
import { bumpDirectoryRevision } from '../lib/revisionManager';
import { clusterCacheManager } from '../lib/clusterCacheManager';
import { ADMIN_ONLY_MODULE_SLUGS } from '../lib/railwayHierarchy';

const router = Router();

router.use(authenticate);

// List roles and their module access
router.get('/', async (req: any, res, next) => {
  try {
    const isDeveloper = isDeveloperUser(req.user);

    const roles = await prisma.role.findMany({
      where: isDeveloper ? {} : { name: { not: 'Developer' } },
      include: {
        roleModules: {
          include: { module: true }
        }
      }
    });
    res.json(roles);
  } catch (error) {
    next(error);
  }
});

// Admin/Roles Manager only below
router.use(requireModule('roles'), requireAdmin);

const RESERVED_ADMIN_ROLE_NAMES = new Set([
  'developer',
  'admin',
  'administrator',
  'system admin',
]);

function isReservedAdminRoleName(name: string): boolean {
  return RESERVED_ADMIN_ROLE_NAMES.has(name.trim().toLowerCase());
}

async function includesAdminOnlyModule(moduleIds: number[]): Promise<boolean> {
  if (moduleIds.length === 0) return false;
  const adminOnlyMods = await prisma.module.findMany({
    where: {
      id: { in: moduleIds },
      slug: { in: Array.from(ADMIN_ONLY_MODULE_SLUGS) },
    },
    select: { id: true },
  });
  return adminOnlyMods.length > 0;
}

const roleSchema = z.object({
  name: z.string().min(1),
  moduleIds: z.array(z.number().int()),
});

router.post('/', async (req, res, next) => {
  try {
    const data = roleSchema.parse(req.body);

    if (isReservedAdminRoleName(data.name)) {
      return res.status(403).json({ error: 'Cannot create a reserved administrative role' });
    }
    if (await includesAdminOnlyModule(data.moduleIds)) {
      return res.status(400).json({ error: 'Gate Management is strictly restricted to Admin / Developer roles' });
    }
    
    // Check if role exists
    const existing = await prisma.role.findUnique({ where: { name: data.name } });
    if (existing) {
      return res.status(400).json({ error: 'Role already exists' });
    }

    const role = await prisma.role.create({
      data: {
        name: data.name,
        roleModules: {
          create: data.moduleIds.map(id => ({ moduleId: id }))
        }
      },
      include: {
        roleModules: { include: { module: true } }
      }
    });

    await bumpDirectoryRevision([], true);
    clusterCacheManager.invalidateAll();

    res.status(201).json(role);
  } catch (error) {
    next(error);
  }
});

router.put('/:id', async (req, res, next) => {
  try {
    const id = parseInt(req.params.id, 10);
    if (!Number.isInteger(id) || id <= 0) {
      return res.status(400).json({ error: 'Invalid role ID' });
    }
    const data = roleSchema.parse(req.body);

    const role = await prisma.role.findUnique({ where: { id } });
    if (!role) {
      return res.status(404).json({ error: 'Role not found' });
    }
    
    if (isReservedAdminRoleName(role.name) || isReservedAdminRoleName(data.name)) {
      return res.status(403).json({ error: 'Cannot modify or rename to a reserved administrative role' });
    }
    if (await includesAdminOnlyModule(data.moduleIds)) {
      return res.status(400).json({ error: 'Gate Management is strictly restricted to Admin / Developer roles' });
    }

    const updatedRole = await prisma.$transaction(async (tx) => {
      await tx.roleModule.deleteMany({
        where: { roleId: id }
      });

      return tx.role.update({
        where: { id },
        data: {
          name: data.name,
          roleModules: {
            create: data.moduleIds.map(modId => ({ moduleId: modId }))
          }
        },
        include: {
          roleModules: { include: { module: true } }
        }
      });
    });

    await bumpDirectoryRevision([], true);
    clusterCacheManager.invalidateAll();

    res.json(updatedRole);
  } catch (error) {
    next(error);
  }
});

router.delete('/:id', async (req, res, next) => {
  try {
    const id = parseInt(req.params.id, 10);
    if (!Number.isInteger(id) || id <= 0) {
      return res.status(400).json({ error: 'Invalid role ID' });
    }
    
    const role = await prisma.role.findUnique({ 
      where: { id },
      include: { _count: { select: { users: true } } } 
    });
    
    if (!role) {
      return res.status(404).json({ error: 'Role not found' });
    }
    
    if (isReservedAdminRoleName(role.name)) {
      return res.status(403).json({ error: 'Cannot delete a reserved administrative role' });
    }

    if (role._count.users > 0) {
      return res.status(400).json({ error: 'Cannot delete role that has assigned users' });
    }

    await prisma.role.delete({ where: { id } });
    await bumpDirectoryRevision([], true);
    clusterCacheManager.invalidateAll();
    res.json({ success: true });
  } catch (error) {
    next(error);
  }
});

export default router;
