/**
Copyright 2014-2026 Robert McNeel and Associates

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

using ccl.Attributes;
using ccl.ShaderNodes.Sockets;
using System;
using System.Xml;

namespace ccl.ShaderNodes
{
	public class VolumeCoefficientsInputs : Inputs
	{
		public VectorSocket ScatterCoefficients { get; set; }
		public VectorSocket AbsorptionCoefficients { get; set; }
		public FloatSocket Anisotropy { get; set; }
		public VectorSocket EmissionCoefficients { get; set; }

		public VolumeCoefficientsInputs(ShaderNode parentNode)
		{
			ScatterCoefficients = new VectorSocket(parentNode, "Scatter Coefficients", "scatter_coeffs");
			AddSocket(ScatterCoefficients);
			AbsorptionCoefficients = new VectorSocket(parentNode, "Absorption Coefficients", "absorption_coeffs");
			AddSocket(AbsorptionCoefficients);
			Anisotropy = new FloatSocket(parentNode, "Anisotropy", "anisotropy");
			AddSocket(Anisotropy);
			EmissionCoefficients = new VectorSocket(parentNode, "Emission Coefficients", "emission_coeffs");
			AddSocket(EmissionCoefficients);
		}
	}

	public class VolumeCoefficientsOutputs : Outputs
	{
		public ClosureSocket Volume { get; set; }

		public VolumeCoefficientsOutputs(ShaderNode parentNode)
		{
			Volume = new ClosureSocket(parentNode, "Volume", "volume");
			AddSocket(Volume);
		}
	}

	/// <summary>
	/// A volume given directly by its scattering, absorption and emission coefficients, per channel.
	/// </summary>
	[ShaderNode("volume_coefficients")]
	public class VolumeCoefficientsNode : ShaderNode
	{
		public VolumeCoefficientsInputs ins => (VolumeCoefficientsInputs)inputs;
		public VolumeCoefficientsOutputs outs => (VolumeCoefficientsOutputs)outputs;

		public VolumeCoefficientsNode(Shader shader) : this(shader, "a volume coefficients node") { }

		public VolumeCoefficientsNode(Shader shader, string name) :
			base(shader, name)
		{
			FinalizeConstructor();
		}

		internal VolumeCoefficientsNode(Shader shader, IntPtr shaderNodePtr) : base(shader, shaderNodePtr)
		{
			FinalizeConstructor();
		}

		private void FinalizeConstructor()
		{
			inputs = new VolumeCoefficientsInputs(this);
			outputs = new VolumeCoefficientsOutputs(this);
			ins.ScatterCoefficients.Value = new float4(1.0f, 1.0f, 1.0f, 0.0f);
			ins.AbsorptionCoefficients.Value = new float4(1.0f, 1.0f, 1.0f, 0.0f);
			ins.Anisotropy.Value = 0.0f;
			ins.EmissionCoefficients.Value = new float4(0.0f, 0.0f, 0.0f, 0.0f);
		}

		internal override void ParseXml(XmlReader xmlNode)
		{
			Utilities.Instance.get_float4(ins.ScatterCoefficients, xmlNode.GetAttribute("scatter_coeffs"));
			Utilities.Instance.get_float4(ins.AbsorptionCoefficients, xmlNode.GetAttribute("absorption_coeffs"));
			Utilities.Instance.get_float(ins.Anisotropy, xmlNode.GetAttribute("anisotropy"));
			Utilities.Instance.get_float4(ins.EmissionCoefficients, xmlNode.GetAttribute("emission_coeffs"));
		}
	}
}
