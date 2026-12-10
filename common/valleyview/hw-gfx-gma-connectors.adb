--
-- Copyright (C) 2020 Angel Pons <th3fanbus@gmail.com>
-- Copyright (C) 2026 Matt DeVillier <matt.devillier@gmail.com>
--
-- This program is free software; you can redistribute it and/or modify
-- it under the terms of the GNU General Public License as published by
-- the Free Software Foundation; either version 2 of the License, or
-- (at your option) any later version.
--
-- This program is distributed in the hope that it will be useful,
-- but WITHOUT ANY WARRANTY; without even the implied warranty of
-- MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
-- GNU General Public License for more details.
--

with HW.GFX.GMA.Config;
with HW.GFX.GMA.Config_Helpers;
with HW.GFX.GMA.Panel;
with HW.GFX.GMA.PLLs;
with HW.GFX.GMA.DPIO;
with HW.GFX.GMA.DPIO_CHV;
with HW.GFX.GMA.Registers;
with HW.GFX.GMA.SoC.DP;
with HW.GFX.GMA.SoC.HDMI;
with HW.GFX.GMA.SoC.VGA;

with HW.Debug;
with GNAT.Source_Info;

package body HW.GFX.GMA.Connectors
is

   use type SoC.SoC_Port;

   -- The power sequencer and backlight PWM of a panel belong to a pipe.
   Panel_Pipe : constant array (Valid_Panels) of PLLs.DPLL_Pipe :=
     (Panel_1 => Primary,
      Panel_2 => Secondary);

   -- Panels can only be attached to the ports driven by pipes A and B.
   subtype Panel_Port is SoC.SoC_Port range DIGI_B .. DIGI_C;

   function Lane_Count (Port_Cfg : Port_Config) return DP_Lane_Count is
     (if Port_Cfg.Display = DP
      then Port_Cfg.DP.Lane_Count
      else DP_Lane_Count_4);

   -- Port clock in kHz, like in i915.
   function Port_Clock (Port_Cfg : Port_Config) return Int64 is
     (if Port_Cfg.Display = DP
      then DP_Symbol_Rate (Port_Cfg.DP.Bandwidth) / 1_000
      else Port_Cfg.Mode.Dotclock / 1_000);

   procedure Post_Reset_Off is null;

   -- A power sequencer only works with a DP port after it locked onto
   -- the port, which needs the port to be enabled once while the DPLL
   -- of the pipe runs. Do it before probing, so we can power up the
   -- panel for the AUX transfers.
   procedure Initialize
   is
      Was_On, Success : Boolean;
   begin
      for Panel in Valid_Panels loop
         declare
            Port : constant Port_Type := Config.Panel_Ports (Panel);
            Pipe : constant PLLs.DPLL_Pipe := Panel_Pipe (Panel);
         begin
            if Port in Active_Port_Type and then
               Config_Helpers.To_Display_Type (Port) = DP and then
               Config_Helpers.To_GPU_Port (Pipe, Port) in Panel_Port
            then
               declare
                  GPU_Port : constant Panel_Port :=
                     Config_Helpers.To_GPU_Port (Pipe, Port);
               begin
                  PLLs.On_RBR (Pipe, GPU_Port, Was_On, Success);
                  if Success then
                     SoC.DP.Kick_Power_Sequencer (GPU_Port, Pipe);
                  end if;
                  if not Was_On then
                     PLLs.Off_RBR (Pipe, GPU_Port);
                  end if;
               end;
            end if;
         end;
      end loop;
   end Initialize;

   ----------------------------------------------------------------------------

   procedure Prepare
     (Port     : in     Active_Port_Type;
      Port_Cfg : in out Port_Config;
      Success  :    out Boolean)
   is
   begin
      Success := True;
   end Prepare;

   ----------------------------------------------------------------------------

   -- Disables everything Pre_On() enabled after the lanes were powered.
   procedure CHV_Off (Pipe : Pipe_Index; Port_Cfg : Port_Config)
   with
      Pre => Port_Cfg.Port in SoC.SoC_Port
   is
   begin
      if Port_Cfg.Display = DP then
         SoC.DP.Off (Port_Cfg.Port);
      elsif Port_Cfg.Display = HDMI then
         SoC.HDMI.Off (Port_Cfg.Port);
      end if;
      DPIO_CHV.Data_Lane_Soft_Reset
        (Port        => Port_Cfg.Port,
         Lane_Count  => Lane_Count (Port_Cfg),
         Reset       => True);
      PLLs.Off (Pipe);
      PLLs.PHY_Post_PLL_Disable (Pipe, Port_Cfg.Port);
   end CHV_Off;

   procedure CHV_Pre_On
     (Pipe     : in     Pipe_Index;
      Port_Cfg : in     Port_Config;
      Success  :    out Boolean)
   with
      Pre => Port_Cfg.Port in SoC.SoC_Port
   is
   begin
      -- Pipe B has a blender, it has to be in legacy mode.
      if Pipe = Secondary then
         Registers.Write (Registers.CHV_BLEND_B, 0);
         Registers.Write (Registers.CHV_CANVAS_B, 0);
      end if;

      if Port_Cfg.Display = HDMI then
         SoC.HDMI.Prepare (Port_Cfg, Pipe);
      end if;
      PLLs.PHY_Pre_PLL_Enable (Pipe, Port_Cfg.Port, Lane_Count (Port_Cfg));
      PLLs.On (Pipe, Port_Cfg, Success);

      if Success then
         DPIO_CHV.Pre_Encoder_Enable
           (Port        => Port_Cfg.Port,
            Lane_Count  => Lane_Count (Port_Cfg),
            Port_Clock  => Port_Clock (Port_Cfg));
         if Port_Cfg.Display = HDMI then
            SoC.HDMI.On (Port_Cfg.Port, Success);
         else
            SoC.DP.Pre_Training (Port_Cfg, Pipe);
            Panel.On (Port_Cfg.Panel, Wait => True);
            SoC.DP.Train (Port_Cfg, Success);
         end if;
      end if;

      PLLs.PHY_Post_Encoder_Enable;

      if not Success then
         CHV_Off (Pipe, Port_Cfg);
      end if;
   end CHV_Pre_On;

   -- The DPLL of the pipe has to be enabled after the PHY preparation
   -- and before the encoder setup, so we enable everything up to the
   -- port here, before the pipe is enabled, like i915 does.
   procedure Pre_On
     (Pipe        : in     Pipe_Index;
      Port_Cfg    : in     Port_Config;
      PLL_Hint    : in     Word32;
      Success     :    out Boolean)
   is
   begin
      pragma Debug (Debug.Put_Line (GNAT.Source_Info.Enclosing_Entity));

      Success :=
        (Port_Cfg.Port in SoC.SoC_Port and then
         Port_Cfg.Port <= SoC.Last_Port and then
         Port_Cfg.Display in DP | HDMI) or
        (Config.Has_VLV_DAC and
         Port_Cfg.Port = VGA and Port_Cfg.Display = VGA);

      if Success then
         if Config.Has_Fixed_Port_D_Pipe then
            Success := (Port_Cfg.Port = DIGI_D) = (Pipe = Tertiary);
         else
            Success := Pipe in DPIO.DPIO_Pipe;
         end if;
         pragma Debug (not Success, Debug.Put_Line
           ("ERROR: Port can't be driven by this pipe."));
      end if;

      if Success and Port_Cfg.Panel in Valid_Panels then
         Success := Pipe = Panel_Pipe (Port_Cfg.Panel);
         pragma Debug (not Success, Debug.Put_Line
           ("ERROR: Panel can't be driven by this pipe."));
      end if;

      if Success and Port_Cfg.Display = VGA then
         -- The DAC doesn't use the PHY and is enabled after the pipe.
         PLLs.On (Pipe, Port_Cfg, Success);
      elsif Success and Config.Has_CHV_PHY then
         CHV_Pre_On (Pipe, Port_Cfg, Success);
      elsif Success and Port_Cfg.Port in DPIO.DPIO_Port then
         if Port_Cfg.Display = HDMI then
            SoC.HDMI.Prepare (Port_Cfg, Pipe);
         end if;
         DPIO.Pre_PLL_Enable (Port_Cfg.Port);
         PLLs.On (Pipe, Port_Cfg, Success);

         if Success then
            DPIO.Pre_Encoder_Enable (Pipe, Port_Cfg.Port);
            if Port_Cfg.Display = HDMI then
               SoC.HDMI.On (Port_Cfg.Port, Success);
            else
               SoC.DP.Pre_Training (Port_Cfg, Pipe);
               Panel.On (Port_Cfg.Panel, Wait => True);
               SoC.DP.Train (Port_Cfg, Success);
               if not Success then
                  SoC.DP.Off (Port_Cfg.Port);
                  PLLs.Off (Pipe);
               end if;
            end if;
         end if;
      else
         Success := False;
      end if;
   end Pre_On;
   procedure Post_On
     (Pipe     : in     Pipe_Index;
      Port_Cfg : in     Port_Config;
      PLL_Hint : in     Word32;
      Success  :    out Boolean)
   is
   begin
      pragma Debug (Debug.Put_Line (GNAT.Source_Info.Enclosing_Entity));

      if Port_Cfg.Display = VGA then
         SoC.VGA.On (Pipe, Port_Cfg.Mode);
      end if;

      Panel.On (Port_Cfg.Panel, Wait => False);
      Panel.Backlight_On (Port_Cfg.Panel);

      Success := True;
   end Post_On;

   ----------------------------------------------------------------------------

   procedure Pre_Off (Pipe : Pipe_Index; Port_Cfg : Port_Config)
   is
   begin
      pragma Debug (Debug.Put_Line (GNAT.Source_Info.Enclosing_Entity));

      Panel.Backlight_Off (Port_Cfg.Panel);
      Panel.Off (Port_Cfg.Panel);

      if Port_Cfg.Port in SoC.SoC_Port and Port_Cfg.Display = HDMI then
         SoC.HDMI.Off (Port_Cfg.Port);
      elsif Port_Cfg.Display = VGA then
         SoC.VGA.Off;
      end if;
   end Pre_Off;

   procedure Post_Off (Pipe : Pipe_Index; Port_Cfg : Port_Config)
   is
   begin
      pragma Debug (Debug.Put_Line (GNAT.Source_Info.Enclosing_Entity));

      if Config.Has_CHV_PHY and Port_Cfg.Port in SoC.SoC_Port then
         CHV_Off (Pipe, Port_Cfg);
      else
         if Port_Cfg.Port in DPIO.DPIO_Port then
            if Port_Cfg.Display = HDMI then
               DPIO.Reset_Lanes (Port_Cfg.Port);
            elsif Port_Cfg.Display = DP then
               SoC.DP.Off (Port_Cfg.Port);
            end if;
         end if;

         PLLs.Off (Pipe);
      end if;
   end Post_Off;

   ----------------------------------------------------------------------------

   procedure Pre_All_Off
   is
   begin
      pragma Debug (Debug.Put_Line (GNAT.Source_Info.Enclosing_Entity));

      for P in Valid_Panels loop
         Panel.Backlight_Off (P);
         Panel.Off (P);
      end loop;
   end Pre_All_Off;

   procedure Post_All_Off
   is
   begin
      pragma Debug (Debug.Put_Line (GNAT.Source_Info.Enclosing_Entity));

      SoC.DP.All_Off;
      SoC.HDMI.All_Off;
      SoC.VGA.Off;
   end Post_All_Off;

   ----------------------------------------------------------------------------

   procedure Arrange_Pipe_Assignments (Configs : in out Pipe_Configs)
   is
   begin
      if Config.Has_Fixed_Port_D_Pipe then
         for Pipe in Primary .. Secondary loop
            if Configs (Pipe).Port in DP3 | HDMI3 then
               declare
                  Tmp : constant Pipe_Config := Configs (Tertiary);
               begin
                  Configs (Tertiary) := Configs (Pipe);
                  Configs (Pipe) := Tmp;
               end;
            end if;
         end loop;
      end if;

      for P in Valid_Panels loop
         for Pipe in Pipe_Index loop
            if Pipe /= Panel_Pipe (P) and then
               Configs (Pipe).Port /= Disabled and then
               Config_Helpers.To_Panel (Configs (Pipe).Port) = P
            then
               declare
                  Tmp : constant Pipe_Config := Configs (Panel_Pipe (P));
               begin
                  Configs (Panel_Pipe (P)) := Configs (Pipe);
                  Configs (Pipe) := Tmp;
               end;
            end if;
         end loop;
      end loop;
   end Arrange_Pipe_Assignments;

end HW.GFX.GMA.Connectors;
