/**
Copyright 2014-2017 Robert McNeel and Associates

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
**/

#include <cassert>

#include "internal_types.h"

ccl::Object* cycles_scene_add_object(ccl::Session* session_id)
{
	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) 
	{
		auto ob = sce->create_node<ccl::Object>();

		// Identity until cycles_scene_object_set_matrix.
		ob->set_tfm(ccl::transform_identity());

		logger.logit("Added object ", sce->objects.size() - 1, " to scene ", session_id);

		ob->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);

		return ob;
	}

	return nullptr;
}

void cycles_scene_object_set_geometry(ccl::Session* session_id, ccl::Object* object, ccl::Geometry* geometry)
{
	assert(object);
	assert(geometry);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce))
	{
		ccl::Geometry* old_geometry = object->get_geometry();
		object->set_geometry(geometry);
		object->tag_update(sce);

		/* Switching an existing object to another mesh doesn't rebuild the BVH on its own. */
		if (old_geometry && old_geometry != geometry)
			sce->object_manager->tag_update(sce, ccl::ObjectManager::OBJECT_ADDED);

		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
	}
}

void cycles_object_tag_update(ccl::Session* session_id, ccl::Object* object)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) 
	{
		object->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
	}
}

void cycles_scene_object_set_visibility(ccl::Session* session_id, ccl::Object* object, unsigned int visibility)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) 
	{
		/* Stray bits trip an assert in Object::visibility_for_tracing() on the upload
		 * thread, stalling the render far from the caller. Log and drop them here. */
		if (visibility & ~static_cast<unsigned int>(ccl::PATH_RAY_VISIBILITY_ALL)) {
			ccycles_diag("cycles_scene_object_set_visibility: mask 0x%x has bits outside "
			             "PATH_RAY_VISIBILITY_ALL (0x%x); ignoring them\n",
			             visibility, static_cast<unsigned int>(ccl::PATH_RAY_VISIBILITY_ALL));
			visibility &= static_cast<unsigned int>(ccl::PATH_RAY_VISIBILITY_ALL);
		}
		object->set_visibility(visibility);
		object->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
	}
}

void cycles_scene_object_set_shader(ccl::Session *session_id,
									ccl::Object *object,
									ccl::Shader *shader_id)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if (!scene_find(session_id, &sce))
		return;

	ccl::Geometry* geometry = object->get_geometry();
	object->set_shader(shader_id);

	bool already_exists = false;

	int shid = 0;
	ccl::array<ccl::Node *> used_shaders = geometry->get_used_shaders();
	for (ccl::Node* node : used_shaders)
	{
		if (node == shader_id) {
			already_exists = true;
			break;
		}
		shid++;
	}

	if (!already_exists)
	{
		used_shaders.push_back_slow(shader_id);
		geometry->set_used_shaders(used_shaders);

		shader_id->tag_update(sce);
		shader_id->tag_used(sce);
		object->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
		shid = used_shaders.size() - 1;
	}

	if (geometry->is_mesh())
	{
		ccl::Mesh *mesh = static_cast<ccl::Mesh *>(geometry);
		auto shids = mesh->get_shader();
		/* Mesh::shader is one entry per triangle, whatever size it arrives with
		 * (meshes have arrived with one per corner). */
		const size_t num_tris = (size_t)mesh->num_triangles();
		if (shids.size() != num_tris) {
			ccycles_diag("shader index array was %zu for %zu triangles; resizing\n",
			             shids.size(), num_tris);
			shids.resize(num_tris);
		}
		for (size_t i = 0; i < shids.size(); i++)
		{
			shids[i] = shid;
		}
		mesh->set_shader(shids);
	}

}

void cycles_scene_object_set_is_shadowcatcher(ccl::Session* session_id, ccl::Object* object, bool is_shadowcatcher)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		object->set_is_shadow_catcher(is_shadowcatcher);
		object->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
	}
}

void cycles_scene_object_set_is_solid(ccl::Session* session_id, ccl::Object* object, bool is_solid)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		object->set_is_solid(is_solid);
		object->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
	}
}

void cycles_scene_object_set_mesh_light_no_cast_shadow(ccl::Session* session_id, ccl::Object* object, bool mesh_light_no_cast_shadow)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		object->set_mesh_light_no_cast_shadow(mesh_light_no_cast_shadow);
		object->tag_update(sce);
		sce->light_manager->tag_update(sce, ccl::LightManager::UPDATE_ALL);
	}
}

static void _cycles_scene_object_set_transform(ccl::Session* session_id, ccl::Object* object, unsigned int transform_type,
	float a, float b, float c, float d,
	float e, float f, float g, float h,
	float i, float j, float k, float l
	)
{
	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		ccl::Transform mat = ccl::make_transform(a, b, c, d, e, f, g, h, i, j, k, l);
		switch (transform_type) {
		case 0:
			object->set_tfm(mat);
			break;
		case 1:
			ccl::Transform ocs_inverse = transform_inverse(mat);
			object->set_ocs_frame(ocs_inverse);
			object->set_ocs_frame_normal(transform_transposed_inverse(ocs_inverse));
			object->set_use_ocs_frame(mat != ccl::transform_identity());
			break;
		}
		object->tag_update(sce);
	}
}

void cycles_scene_object_set_matrix(ccl::Session* session_id, ccl::Object* object,
	float a, float b, float c, float d,
	float e, float f, float g, float h,
	float i, float j, float k, float l
	)
{
	assert(object);

	_cycles_scene_object_set_transform(session_id, object, 0,
		a, b, c, d,
		e, f, g, h,
		i, j, k, l);
}

void cycles_scene_object_set_ocs_frame(ccl::Session* session_id, ccl::Object* object,
	float a, float b, float c, float d,
	float e, float f, float g, float h,
	float i, float j, float k, float l
	)
{
	assert(object);

	_cycles_scene_object_set_transform(session_id, object, 1,
		a, b, c, d,
		e, f, g, h,
		i, j, k, l);
}

void cycles_scene_object_set_primitive_mapping(ccl::Session* session_id, ccl::Object* object,
	int type,
	int channel,
	unsigned int capped,
	unsigned int divided,
	const float* xforms
	)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		const bool use = (type == ccl::NODE_RHINO_MAPPING_PLANE || type == ccl::NODE_RHINO_MAPPING_CYLINDER ||
		                  type == ccl::NODE_RHINO_MAPPING_SPHERE) && xforms != nullptr;

		ccl::Transform tfm[3] = { ccl::transform_identity(), ccl::transform_identity(), ccl::transform_identity() };
		if (use) {
			for (int t = 0; t < 3; t++) {
				const float* f = xforms + 12 * t;
				tfm[t] = ccl::make_transform(f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8], f[9], f[10], f[11]);
			}
		}

		// The SVM UV lookup identifies the UV map by this id, see NODE_TEXCO_UV_MAYBE_PRIMITIVE.
		const ccl::ustring uvmap(ccl::string_printf("uvmap%d", channel));
		const ccl::uint attr = use ? (ccl::uint)sce->shader_manager->get_attribute_id(uvmap) : 0;

		object->set_primitive_mapping_type(use ? type : ccl::NODE_RHINO_MAPPING_NONE);
		object->set_primitive_mapping_attr(attr);
		object->set_primitive_mapping_capped(use && capped != 0);
		object->set_primitive_mapping_divided(use && divided != 0);
		object->set_primitive_mapping_P(tfm[0]);
		object->set_primitive_mapping_N(tfm[1]);
		object->set_primitive_mapping_uvw(tfm[2]);
		object->tag_update(sce);
	}
}


void cycles_object_set_pass_id(ccl::Session* session_id, ccl::Object* object, int pass_id)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) 
	{
		object->set_pass_id(pass_id);
	}
}

void cycles_object_set_random_id(ccl::Session* session_id, ccl::Object* object, unsigned int random_id)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		object->set_random_id(random_id);
	}
}

void cycles_object_set_clipping_plane_mask(ccl::Session* session_id, ccl::Object* object, unsigned int mask)
{
	assert(object);

	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		object->set_clipping_plane_mask(mask);
	}
}

void cycles_scene_clear_clipping_planes(ccl::Session* session_id)
{
	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		sce->clipping_planes.clear();
		sce->object_manager->need_clipping_plane_update = true;
	}
}

unsigned int cycles_scene_add_clipping_plane(ccl::Session* session_id, float a, float b, float c, float d)
{
	ccl::Scene* sce = nullptr;
	if(scene_find(session_id, &sce)) {
		ccl::float4 cp = ccl::make_float4(a, b, c, d);
		sce->clipping_planes.push_back(cp);

		logger.logit("Added clipping plane ", sce->clipping_planes.size() - 1, " to scene ", session_id);

		sce->object_manager->need_clipping_plane_update = true;

		return (unsigned int)(sce->clipping_planes.size() - 1);
	}

	return UINT_MAX;
}
